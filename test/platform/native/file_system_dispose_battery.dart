/// Dispose of a bucket with a call in flight: it waits for the call, gives the
/// owner file up only past its bound, and completes once.
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:cellar/src/foundation/event_loop/event_loop.dart';
import 'package:test/test.dart';

import '../../harness/hold.dart';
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

void registerFileSystemDisposeTests() {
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
