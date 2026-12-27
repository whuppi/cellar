/// Dispose of a bucket with a call in flight: it waits for the call, gives the
/// owner file up only past its bound, and completes once.
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:cellar/backend.dart' show Durability;
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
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

/// A disk whose next flush is held while [hold] is set: a native call that has
/// not come back.
final class _HeldFlush extends VolatileFileSystem {
  Hold? hold;

  @override
  Future<void> flush({
    required List<String> files,
    required List<String> folders,
    required Durability level,
  }) async {
    final held = hold;
    hold = null;
    await held?.arrive();
    await super.flush(files: files, folders: folders, level: level);
  }

  /// Whether the owner [id] of the store at [bucket] is alive to every other
  /// instance: its file is there and its lock is taken.
  Future<bool> ownerLives(String bucket, String id) async {
    final path = '$bucket/.cellar/owners/$id';
    return await fileExists(path) && await isLockFree(path) == false;
  }
}

/// Opens the named pipe at [path] to read: a native call that comes back only
/// once somebody opens it to write.
void Function() _openPipe(String path) =>
    () => File(path).openSync().closeSync();

void registerFileSystemDisposeTests() {
  test('a native call that outlives the dispose keeps the owner until it has '
      'ended', () async {
    final disk = _HeldFlush();
    final backend = fileSystemBackendWithSeams(
      '/bucket',
      os: disk,
      ownerId: _ownerId,
      disposeWait: Duration.zero,
    );
    await backend.write('x', Uint8List(3));
    expect(await disk.ownerLives('/bucket', _ownerId), isTrue);

    final native = disk.hold = Hold();
    final write = backend
        .write('a', Uint8List(3))
        .then<void>((_) {}, onError: (Object _) {});
    await native.reached;
    await backend.dispose();
    expect(
      await disk.ownerLives('/bucket', _ownerId),
      isTrue,
      reason: 'the call still runs, and another instance may take its files',
    );

    native.release();
    await write;
    for (var i = 0; i < 20; i++) {
      await eventLoopTurn();
    }
    expect(
      await disk.ownerLives('/bucket', _ownerId),
      isFalse,
      reason: 'the call has ended, and the owner goes with it',
    );
  });

  test(
    'dispose returns at its bound when the native helper never answers',
    () async {
      final root = await makeTempDir('fs_helper_');
      addTearDown(() => root.delete(recursive: true));
      final pipe = '${root.path}/pipe';
      final made = Process.runSync('mkfifo', [pipe]);
      expect(made.exitCode, 0, reason: '${made.stderr}');
      final backend = fileSystemBackendWithSeams(
        '${root.path}/bucket',
        ownerId: _ownerId,
        disposeWait: const Duration(milliseconds: 200),
      );
      await backend.write('x', Uint8List(3));
      final native = helperIsolate.run(_openPipe(pipe));
      addTearDown(() async {
        File(pipe).openSync(mode: FileMode.writeOnly).closeSync();
        await native;
      });
      await backend.dispose().boundedStep(
        const Duration(seconds: 3),
        'the dispose returns while the helper is in its call',
      );
    },
    skip: Platform.isWindows ? 'Windows has no pipe in a folder' : false,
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

    test('a stream that fails after dispose gave the write up gives its own '
        'error, and its temp waits for the sweep', () async {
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
      final ended = expectLater(write, throwsA(isA<_TornSource>()));
      await filling.future;
      await backend.dispose();
      source.addError(const _TornSource());
      await ended;
      await source.close();
      expect(File('$bucket/.cellar/owners/$_ownerId').existsSync(), isTrue);

      final next = fileSystemBackendWithSeams(bucket);
      expect(await next.exists('a'), isFalse);
      expect([
        for (final entry in Directory(bucket).listSync())
          if (entry is File) entry.path,
      ], isEmpty);
      await next.dispose();
    });

    test('a second dispose returns the first call\'s future', () async {
      final backend = fileSystemBackendWithSeams(bucket, ownerId: _ownerId);
      expect(identical(backend.dispose(), backend.dispose()), isTrue);
      await backend.dispose();
    });
  });
}
