/// A write temp that a crash left behind goes by the sweep when its owner's
/// lock is free, and stays while its owner lives.
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:cellar/src/contract/errors.dart';
import 'package:test/test.dart';

import '../../harness/volatile_file_system.dart';

Uint8List bytes(String text) => Uint8List.fromList(text.codeUnits);

/// A disk that records whether a stripe lock was held while a watched file
/// was deleted.
final class _DeleteProbeDisk extends VolatileFileSystem {
  String? watching;
  bool? stripeHeldAtDelete;

  @override
  Future<void> deleteFile(String path) async {
    if (path == watching) {
      stripeHeldAtDelete = heldLockPaths.any(
        (held) => held.contains('/.cellar/locks/'),
      );
    }
    await super.deleteFile(path);
  }
}

void registerFileSystemWriteTempTests() {
  group('the write temp sweep', () {
    test('a write temp of a dead owner goes, one of a live owner and a user '
        'file stay', () async {
      final disk = VolatileFileSystem();
      final backend = fileSystemBackendWithSeams('/store', os: disk);
      const suffix = FileSystemBackend.writeTempSuffix;
      const dead = '0123456789abcdef';
      const live = 'fedcba9876543210';

      await disk.createFolder('/store/sub');
      await disk.createFolder('/store/.cellar');
      await disk.createFolder('/store/.cellar/owners');
      // The dead owner's file is there and unlocked: the owner is gone.
      await disk.writeFile('/store/.cellar/owners/$dead', bytes(''));
      await disk.writeFile(
        '/store/sub/a$suffix${dead}1111111111111111',
        bytes('x'),
      );
      await disk.writeFile(
        '/store/b$suffix${dead}2222222222222222',
        bytes('y'),
      );
      await disk.writeFile('/store/user', bytes('z'));
      await disk.writeFile(
        '/store/sub/c$suffix${live}3333333333333333',
        bytes('w'),
      );
      final lock = await disk.lockFile('/store/.cellar/owners/$live');
      addTearDown(lock.release);

      await backend.capabilities.leftovers!.sweep();

      expect(
        await disk.fileExists('/store/sub/a$suffix${dead}1111111111111111'),
        isFalse,
      );
      expect(
        await disk.fileExists('/store/b$suffix${dead}2222222222222222'),
        isFalse,
      );
      expect(
        await disk.fileExists('/store/sub/c$suffix${live}3333333333333333'),
        isTrue,
      );
      expect(await disk.fileExists('/store/user'), isTrue);
    });

    test('a write temp of an earlier build is deleted while the key\'s stripe lock is '
        'held', () async {
      final disk = _DeleteProbeDisk();
      final backend = fileSystemBackendWithSeams('/store', os: disk);
      const temp = '/store/x.cellar_write.0123456789abcdef';
      await disk.createFolder('/store');
      await disk.writeFile(temp, bytes('half'));
      disk.watching = temp;

      await backend.capabilities.leftovers!.sweep();

      expect(await disk.fileExists(temp), isFalse);
      expect(
        disk.stripeHeldAtDelete,
        isTrue,
        reason: 'the sweep holds the key\'s stripe lock while deleting',
      );
    });

    test('sweeping a store that does not exist yet does nothing', () async {
      final disk = VolatileFileSystem();
      await fileSystemBackendWithSeams(
        '/store',
        os: disk,
      ).capabilities.leftovers!.sweep();
      expect(disk.mutations, 0);
    });
  });

  group('a delete of a prefix while a write fills', () {
    /// A body of two chunks: the second comes once [release] completes.
    Stream<List<int>> heldBody(Completer<void> release) async* {
      yield [120];
      await release.future;
      yield [121];
    }

    /// Starts a write of [key] whose body is [heldBody], and answers when its
    /// temp is open, so the write is in its fill.
    Future<({Future<void> writing})> holdWrite(
      FileSystemBackend backend,
      VolatileFileSystem disk,
      String key,
      Completer<void> release,
    ) async {
      final opened = Completer<void>();
      disk.onOpenWrite = (path) {
        if (path.contains(FileSystemBackend.writeTempSuffix) &&
            !opened.isCompleted) {
          opened.complete();
        }
      };
      final writing = backend.writeStream(key, heldBody(release));
      await opened.future;
      disk.onOpenWrite = null;
      return (writing: writing);
    }

    test('a delete of x leaves a write of xy whole: it lands after the delete, '
        'and xy is there', () async {
      final disk = VolatileFileSystem();
      final backend = fileSystemBackendWithSeams('/store', os: disk);

      final release = Completer<void>();
      final writing = (await holdWrite(backend, disk, 'xy', release)).writing;
      await backend.deletePrefix('x');
      release.complete();
      await writing;

      expect(await backend.read('xy'), bytes('xy'));
    });

    test('a delete of d/ while a write of d/k fills either lets the write land '
        'or fails it with a WriteError, and leaves no write temp', () async {
      final disk = VolatileFileSystem();
      final backend = fileSystemBackendWithSeams('/store', os: disk);

      final release = Completer<void>();
      final writing = (await holdWrite(backend, disk, 'd/k', release)).writing;
      await backend.deletePrefix('d/');
      release.complete();

      Object? failure;
      try {
        await writing;
      } on Object catch (error) {
        failure = error;
      }
      if (failure == null) {
        expect(await backend.read('d/k'), bytes('xy'));
      } else {
        expect(failure, isA<WriteError>());
        expect(await backend.exists('d/k'), isFalse);
      }
      final leftover = [
        await for (final entry in disk.listFolder('/', recursive: true))
          if (entry.path.contains(FileSystemBackend.writeTempSuffix))
            entry.path,
      ];
      expect(leftover, isEmpty, reason: 'no write temp stays');
    });
  });
}
