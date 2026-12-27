/// Dispose of a bucket with a call in flight: it waits for the call, gives the
/// owner file up only past its bound, and completes once.
library;

import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:cellar/backend.dart' show Durability;
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:cellar/src/backends/file_system/os/current_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/helper_isolate.dart';
import 'package:cellar/src/foundation/event_loop/event_loop.dart';
import 'package:test/test.dart';

import '../../harness/hold.dart';
import '../../harness/step_log.dart';
import '../../harness/temp_dir.dart';
import '../../harness/volatile_file_system.dart';

const _ownerId = 'abcdef0123456789';

/// The error of a caller's stream.
final class _TornSource implements Exception {
  const _TornSource();
}

/// A disk whose first look for a folder, which the opening step takes, is held.
final class _HeldOpening extends VolatileFileSystem {
  final Hold hold = Hold();

  @override
  Future<bool> folderExists(String path) async {
    await hold.arrive();
    return super.folderExists(path);
  }
}

/// A disk that holds one call: the next flush, or the next chunk of a file, as a
/// native call that has not come back.
final class _HeldDisk extends VolatileFileSystem {
  Hold? flushHold;
  Hold? chunkHold;

  /// The chunks that were asked to be written.
  int chunks = 0;

  @override
  Future<void> flush({
    required List<String> files,
    required List<String> folders,
    required Durability level,
  }) async {
    final held = flushHold;
    flushHold = null;
    await held?.arrive();
    await super.flush(files: files, folders: folders, level: level);
  }

  @override
  Future<FileWriter> openWrite(String path) async =>
      _HeldWriter(this, await super.openWrite(path));

  /// Whether [_ownerId] is alive to every other instance: its file is there and
  /// its lock is taken.
  Future<bool> ownerLives() async {
    const path = '/bucket/.cellar/owners/$_ownerId';
    return await fileExists(path) && await isLockFree(path) == false;
  }

  /// Completes when the owner is given up.
  Future<void> ownerGoes() {
    Future<void> gone() async {
      while (await ownerLives()) {
        await eventLoopTurn();
      }
    }

    return gone().boundedStep(_bound, 'the owner is given up');
  }

  /// The temps of [_ownerId] in the bucket's folder.
  Future<List<String>> temps() async => [
    await for (final entry in listFolder('/bucket', recursive: false))
      if (entry.isFile && entry.path.contains(_ownerId)) entry.path,
  ];
}

final class _HeldWriter implements FileWriter {
  _HeldWriter(this._disk, this._inner);

  final _HeldDisk _disk;
  final FileWriter _inner;

  @override
  Future<void> add(List<int> bytes) async {
    _disk.chunks++;
    final held = _disk.chunkHold;
    _disk.chunkHold = null;
    await held?.arrive();
    await _inner.add(bytes);
  }

  @override
  Future<void> close() => _inner.close();
}

const _bound = Duration(seconds: 4);

FileSystemBackend _backendOn(_HeldDisk disk) => fileSystemBackendWithSeams(
  '/bucket',
  os: disk,
  ownerId: _ownerId,
  disposeWait: Duration.zero,
);

/// Opens the named pipe at [path] to read: a native call that comes back only
/// once somebody opens it to write.
void Function() _openPipe(String path) =>
    () => File(path).openSync().closeSync();

/// Disposes a backend while the native helper is in a call that does not come
/// back. In an isolate of its own, which has a helper of its own: the helper
/// stops with its last user, and another backend of the test's isolate may
/// still be one.
Future<void> _disposeBesideStuckHelper(String bucket, String pipe) =>
    Isolate.run(() async {
      final backend = fileSystemBackendWithSeams(
        bucket,
        disposeWait: const Duration(milliseconds: 200),
      );
      await backend.write('x', Uint8List(3));
      // The helper runs before the call that holds it is sent.
      await helperIsolate.run(() => 0);
      helperIsolate.run(_openPipe(pipe)).ignore();
      await backend.dispose();
    });

void registerFileSystemDisposeTests() {
  test('a native call that outlives the dispose keeps the owner until it has '
      'ended', () async {
    final disk = _HeldDisk();
    final backend = _backendOn(disk);
    await backend.write('x', Uint8List(3));
    expect(await disk.ownerLives(), isTrue);

    final native = disk.flushHold = Hold();
    final write = backend
        .write('a', Uint8List(3))
        .then<void>((_) {}, onError: (Object _) {});
    await native.reached;
    await backend.dispose();
    expect(
      await disk.ownerLives(),
      isTrue,
      reason: 'the call still runs, and another instance may take its files',
    );

    native.release();
    await write;
    await disk.ownerGoes();
  });

  test(
    'the file of a call that outlives the dispose stays through the sweep of '
    'another backend, and goes with the next one once the call has ended',
    () async {
      final disk = _HeldDisk();
      final backend = _backendOn(disk);
      final native = disk.chunkHold = Hold();
      final write = backend
          .writeStream('a', Stream.value([1, 2, 3]))
          .then<void>((_) {}, onError: (Object _) {});
      await native.reached;
      await backend.dispose();
      final temps = await disk.temps();
      expect(temps, isNotEmpty);

      final other = fileSystemBackendWithSeams('/bucket', os: disk);
      addTearDown(other.dispose);
      // The first call of a backend sweeps.
      expect(await other.exists('z'), isFalse);
      expect(
        await disk.temps(),
        temps,
        reason: 'the late call still writes it',
      );

      native.release();
      await write;
      await disk.ownerGoes();
      await other.capabilities.leftovers!.sweep();
      expect(await disk.temps(), isEmpty);
      expect(await other.exists('a'), isFalse);
    },
  );

  test(
    'a stream that never ends holds neither its write nor the owner past the '
    'dispose, though its cancel never completes',
    () async {
      final disk = _HeldDisk();
      final backend = _backendOn(disk);
      final listened = Completer<void>();
      var cancelled = false;
      final source = StreamController<List<int>>(
        onListen: listened.complete,
        onCancel: () {
          cancelled = true;
          return Completer<void>().future;
        },
      );
      final write = expectLater(
        backend
            .writeStream('a', source.stream)
            .boundedStep(_bound, 'the write ends with the dispose'),
        throwsStateError,
      );
      await listened.future;
      await backend.dispose();
      await write;
      expect(cancelled, isTrue);
      unawaited(source.close());
      await disk.ownerGoes();
    },
  );

  test(
    'a write whose chunk is in flight at the bound takes no further one',
    () async {
      final disk = _HeldDisk();
      final backend = _backendOn(disk);
      final source = StreamController<List<int>>();
      final native = disk.chunkHold = Hold();
      source.add([1]);
      final write = expectLater(
        backend
            .writeStream('a', source.stream)
            .boundedStep(_bound, 'the write ends'),
        throwsStateError,
      );
      await native.reached;
      await backend.dispose();
      source
        ..add([2])
        ..add([3]);
      unawaited(source.close());
      native.release();
      await write;
      expect(disk.chunks, 1);
      await disk.ownerGoes();
    },
  );

  test('the last handle is disposed while a call outlives the dispose: it does '
      'not wait for the call, which keeps the owner', () async {
    final disk = _HeldDisk();
    final backend = _backendOn(disk);
    await backend.write('x', Uint8List(3));
    final handle = await backend.capabilities.materializer!.materialize('x');
    final native = disk.flushHold = Hold();
    final write = backend
        .write('a', Uint8List(3))
        .then<void>((_) {}, onError: (Object _) {});
    await native.reached;
    await backend.dispose();
    await handle.dispose().boundedStep(_bound, 'the handle is disposed');
    expect(await disk.ownerLives(), isTrue, reason: 'the call still runs');

    native.release();
    await write;
    await disk.ownerGoes();
  });

  test('a handle that outlives the late calls gives the owner up', () async {
    final disk = _HeldDisk();
    final backend = _backendOn(disk);
    await backend.write('x', Uint8List(3));
    final handle = await backend.capabilities.materializer!.materialize('x');
    final native = disk.flushHold = Hold();
    final write = backend
        .write('a', Uint8List(3))
        .then<void>((_) {}, onError: (Object _) {});
    await native.reached;
    await backend.dispose();
    native.release();
    await write;
    for (var i = 0; i < 20; i++) {
      await eventLoopTurn();
    }
    expect(await disk.ownerLives(), isTrue, reason: 'the handle is open');
    await handle.dispose();
    await disk.ownerGoes();
  });

  test(
    'dispose returns at its bound when the native helper never answers',
    () async {
      final root = await makeTempDir('fs_helper_');
      addTearDown(() => root.delete(recursive: true));
      final pipe = '${root.path}/pipe';
      final made = Process.runSync('mkfifo', [pipe]);
      expect(made.exitCode, 0, reason: '${made.stderr}');
      // Lets the helper out of its call, whatever became of the dispose.
      addTearDown(
        () => File(pipe).openSync(mode: FileMode.writeOnly).closeSync(),
      );
      await _disposeBesideStuckHelper('${root.path}/bucket', pipe).boundedStep(
        const Duration(seconds: 3),
        'the dispose returns while the helper is in its call',
      );
    },
    skip: Platform.isMacOS || Platform.isLinux
        ? false
        : 'no mkfifo to make a named pipe with',
  );

  for (final (what, start) in [
    ('a read', (FileSystemBackend store) => store.readStream('a')),
    ('a walk', (FileSystemBackend store) => store.walk('')),
  ]) {
    test('dispose waits for the opening step that $what started, also when '
        'nobody listens to its stream', () async {
      final disk = _HeldOpening();
      final backend = fileSystemBackendWithSeams('/bucket', os: disk);
      start(backend);
      await disk.hold.reached;
      var disposed = false;
      final dispose = backend.dispose().then((_) => disposed = true);
      for (var i = 0; i < 20; i++) {
        await eventLoopTurn();
      }
      expect(disposed, isFalse, reason: 'the opening step still runs');
      disk.hold.release();
      await dispose;
    });
  }

  group('dispose with a write in flight', () {
    late Directory root;
    late String bucket;

    setUp(() async {
      root = await makeTempDir('fs_dispose_');
      bucket = '${root.path}/bucket';
    });
    tearDown(() async => root.delete(recursive: true));

    test(
      'waits for a write held at its fill, and completes when the write ends',
      () async {
        final backend = fileSystemBackendWithSeams(bucket, ownerId: _ownerId);
        final filling = Completer<void>();
        final source = StreamController<List<int>>(
          onListen: () => filling.complete(),
        );
        final write = backend.writeStream('a', source.stream);
        await filling.future;
        var disposed = false;
        final dispose = backend.dispose().then((_) => disposed = true);

        for (var i = 0; i < 100; i++) {
          await Future<void>.microtask(() {});
        }
        expect(disposed, isFalse, reason: 'dispose returned under a write');

        source.add([1, 2, 3]);
        await source.close();
        await write;
        await dispose;
        expect(disposed, isTrue);
        expect(
          File('$bucket/a').readAsBytesSync(),
          Uint8List.fromList([1, 2, 3]),
        );
      },
    );

    test('past its bound, dispose completes and keeps the owner file; the held '
        'write then commits nothing', () async {
      final backend = fileSystemBackendWithSeams(
        bucket,
        ownerId: _ownerId,
        disposeWait: const Duration(milliseconds: 200),
      );
      await backend.write('x', Uint8List.fromList([9]));
      final filling = Completer<void>();
      final source = StreamController<List<int>>(
        onListen: () => filling.complete(),
      );
      final write = backend.writeStream('a', source.stream);
      await filling.future;
      final writeOutcome = write.then<Object?>(
        (_) => null,
        onError: (Object error) => error,
      );

      await backend.dispose();
      expect(
        File('$bucket/.cellar/owners/$_ownerId').existsSync(),
        isTrue,
        reason: 'the owner file is left for the sweep past the bound',
      );

      source.add([1, 2, 3]);
      await source.close();
      final outcome = await writeOutcome;
      expect(
        outcome,
        isA<StateError>().having(
          (error) => error.message,
          'message',
          contains('disposed'),
        ),
        reason: 'the write must fail as disposed, not with a counter\'s error',
      );
      expect(File('$bucket/a').existsSync(), isFalse);
    });

    test('a stream that fails while dispose waits for its write gives its own '
        'error, and leaves no temp', () async {
      final backend = fileSystemBackendWithSeams(bucket, ownerId: _ownerId);
      final filling = Completer<void>();
      final source = StreamController<List<int>>(
        onListen: () => filling.complete(),
      );
      final write = backend.writeStream('a', source.stream);
      final ended = expectLater(write, throwsA(isA<_TornSource>()));
      await filling.future;
      source.add([1, 2, 3]);
      final dispose = backend.dispose();
      source.addError(const _TornSource());
      await ended;
      await source.close();
      await dispose;
      expect([
        for (final entry in Directory(bucket).listSync())
          if (entry is File) entry.path,
      ], isEmpty);
    });

    test(
      'a stream that fails after dispose let go of it is not heard: the write '
      'gives the disposed error, and its temp waits for the sweep',
      () async {
        final backend = fileSystemBackendWithSeams(
          bucket,
          ownerId: _ownerId,
          disposeWait: Duration.zero,
        );
        final filling = Completer<void>();
        final source = StreamController<List<int>>(
          onListen: () => filling.complete(),
        );
        final write = backend.writeStream('a', source.stream);
        final ended = expectLater(write, throwsStateError);
        await filling.future;
        await backend.dispose();
        source.addError(const _TornSource());
        await ended;
        unawaited(source.close());
        expect(File('$bucket/.cellar/owners/$_ownerId').existsSync(), isTrue);

        // The owner goes once the write's last file call has ended.
        final os = currentFileSystemOs();
        Future<void> freed() async {
          while (await os.isLockFree('$bucket/.cellar/owners/$_ownerId') !=
              true) {
            await eventLoopTurn();
          }
        }

        await freed().boundedStep(_bound, 'the owner is given up');
        final next = fileSystemBackendWithSeams(bucket);
        expect(await next.exists('a'), isFalse);
        expect([
          for (final entry in Directory(bucket).listSync())
            if (entry is File) entry.path,
        ], isEmpty);
        await next.dispose();
      },
    );

    test('a second dispose returns the first call\'s future', () async {
      final backend = fileSystemBackendWithSeams(bucket, ownerId: _ownerId);
      expect(identical(backend.dispose(), backend.dispose()), isTrue);
      await backend.dispose();
    });
  });
}
