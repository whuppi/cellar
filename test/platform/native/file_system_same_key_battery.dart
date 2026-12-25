/// Operations on one key at the same time over the filesystem: the shared
/// battery over a real folder and over the volatile disk, under the
/// encryption layer, and the commit orders the battery cannot make by itself.
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:cellar/backend.dart' show EncryptedBackend, WriteOptions;
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:cellar/src/decorators/encrypted/encrypted_backend.dart'
    show encryptedBackendQueued;
import 'package:cellar/src/testing/kit/list_all.dart';
import 'package:cellar/src/testing/same_key/streamed_write.dart'
    show StreamedWrite;
import 'package:test/test.dart';

import '../../batteries/same_key_battery.dart';
import '../../harness/fake_encryptor.dart';
import '../../harness/faulty_backend.dart';
import '../../harness/holding_disk.dart';
import '../../harness/same_key_stacks.dart';
import '../../harness/step_log.dart';
import '../../harness/temp_dir.dart';
import '../../harness/timeouts.dart';
import '../../harness/volatile_file_system.dart';

const _bound = Duration(seconds: 10);

/// A disk that refuses to delete a write temp, or a folder that holds one, as
/// Windows refuses a file some writer still has open.
final class _OpenTempsStayDisk extends VolatileFileSystem {
  static bool _isTemp(String path) => path.contains('.cellar_write.');

  @override
  Future<void> deleteFile(String path) async {
    if (_isTemp(path)) throw FileSystemException('in use', path);
    await super.deleteFile(path);
  }

  @override
  Future<void> deleteFolder(String path, {required bool recursive}) async {
    if (await folderExists(path)) {
      await for (final entry in listFolder(path, recursive: true)) {
        if (_isTemp(entry.path)) throw FileSystemException('in use', path);
      }
    }
    await super.deleteFolder(path, recursive: recursive);
  }

  /// Refuses to rename a folder that holds an open file, as the documentation
  /// of `FileSystemOs.renameFolder` says Windows does.
  @override
  Future<void> renameFolder(String fromPath, String toPath) async {
    await for (final entry in listFolder(fromPath, recursive: true)) {
      if (_isTemp(entry.path)) {
        throw FileSystemException(
          'in use',
          fromPath,
          const OSError('The file is in use by another process', 32),
        );
      }
    }
    await super.renameFolder(fromPath, toPath);
  }
}

bool _bodyTempRename(String from, String to) =>
    from.contains(FileSystemBackend.writeTempSuffix) &&
    !to.endsWith('.meta.json');

Future<void> _noWriteTempIn(Stream<String> paths) async {
  final left = [
    await for (final path in paths)
      if (path.contains(FileSystemBackend.writeTempSuffix)) path,
  ];
  expect(left, isEmpty, reason: 'no write temp is left behind');
}

Stream<String> _pathsOnDisk(VolatileFileSystem disk, String base) async* {
  if (!await disk.folderExists(base)) return;
  await for (final entry in disk.listFolder(base, recursive: true)) {
    yield entry.path;
  }
}

Stream<String> _pathsInFolder(String base) async* {
  final folder = Directory(base);
  if (!await folder.exists()) return;
  await for (final entity in folder.list(recursive: true)) {
    yield entity.path;
  }
}

Uint8List _bytes(int length, int value) =>
    Uint8List.fromList(List.filled(length, value));

void registerFileSystemSameKeyTests() {
  group('one key at the same time on the filesystem', () {
    late Directory tempRoot;
    var counter = 0;
    setUpAll(() async => tempRoot = await makeTempDir('same_key_fs_'));
    tearDownAll(() async {
      try {
        await tempRoot.delete(recursive: true);
      } on FileSystemException {
        // A failed delete is ignored: the folder is left in the temp area.
      }
    });

    InstrumentedSameKeyStack realFolder({
      bool encrypted = false,
      bool checksum = false,
    }) {
      final base = '${tempRoot.path}/${counter++}';
      final files = FileSystemBackend(base, checksum: checksum);
      addTearDown(files.dispose);
      final faulty = FaultyBackend(files);
      final encryptedBackend = encrypted
          ? EncryptedBackend(
              inner: faulty,
              encryptor: FakeEncryptor(
                streamChunkSize: sameKeyEncryptionChunkSize,
              ),
              keyResolver: const FixedKeyResolver('same-key'),
            )
          : null;
      return (
        backend: encryptedBackend ?? files,
        checkResidue: () => _noWriteTempIn(_pathsInFolder(base)),
        holdNextWriteStreamEnd: encrypted
            ? faulty.holdNextWriteStreamEnd
            : null,
        holdNextRangeRead: encrypted ? faulty.holdNextReadRange : null,
        holdNextDeletePrefix: null,
        queued: encryptedBackend == null
            ? (key, count) => fileSystemBackendQueued(files, key, count)
            : (key, count) =>
                  encryptedBackendQueued(encryptedBackend, key, count),
      );
    }

    InstrumentedSameKeyStack volatileDisk({
      bool locks = true,
      bool checksum = false,
    }) {
      final base = '/volatile/${counter++}';
      final disk = HoldingDisk()..lockSupported = locks;
      final backend = fileSystemBackendWithSeams(
        base,
        os: disk,
        checksum: checksum,
      );
      return (
        backend: backend,
        checkResidue: () => _noWriteTempIn(_pathsOnDisk(disk, base)),
        holdNextWriteStreamEnd: null,
        holdNextRangeRead: null,
        holdNextDeletePrefix: disk.holdNextDelete,
        queued: (key, count) => fileSystemBackendQueued(backend, key, count),
      );
    }

    runSameKeyBattery(
      'FileSystemBackend over a folder',
      realFolder,
      serialisesStreams: false,
    );
    runSameKeyBattery(
      'FileSystemBackend over VolatileFileSystem',
      volatileDisk,
      serialisesStreams: false,
      holdsPrefixDelete: true,
    );
    runSameKeyBattery(
      'FileSystemBackend over a folder with a checksum',
      () => realFolder(checksum: true),
      serialisesStreams: false,
    );
    runSameKeyBattery(
      'FileSystemBackend over VolatileFileSystem with a checksum',
      () => volatileDisk(checksum: true),
      serialisesStreams: false,
      holdsPrefixDelete: true,
    );
    runSameKeyBattery(
      'FileSystemBackend over a disk without file locks',
      () => volatileDisk(locks: false),
      serialisesStreams: false,
      holdsPrefixDelete: true,
    );
    runSameKeyBattery(
      'EncryptedBackend over FileSystemBackend',
      () => realFolder(encrypted: true),
      serialisesStreams: false,
      holdsStreamEnd: false,
      holdsRangeRead: true,
      encrypts: true,
    );

    test(
      'two writes of one key with different metadata leave the metadata of the '
      'body that is there, whichever renames last',
      () async {
        final disk = HoldingDisk();
        final backend = fileSystemBackendWithSeams('/store', os: disk);
        final bytesA = _bytes(40, 1);
        final bytesB = _bytes(70, 2);
        final held = disk.holdNextRename(_bodyTempRename);
        final a = backend.write(
          'k',
          bytesA,
          const WriteOptions(contentType: 'type/a', metadata: {'writer': 'a'}),
        );
        await held.reached.boundedStep(
          _bound,
          'the held call reaches its hold',
        );
        var bDone = false;
        final b = backend
            .write(
              'k',
              bytesB,
              const WriteOptions(
                contentType: 'type/b',
                metadata: {'writer': 'b'},
              ),
            )
            .then((_) => bDone = true);
        await fileSystemBackendQueued(
          backend,
          'k',
          1,
        ).boundedStep(_bound, 'B takes its place in the key queue behind A');
        expect(bDone, isFalse, reason: 'B waits in the queue');
        expect(
          await backend.exists('k'),
          isFalse,
          reason: 'neither write has committed while A holds the rename',
        );
        held.release();
        await Future.wait([a, b])
            .boundedStep(_bound, 'every concurrent call finishes');

        final info = (await backend.head('k'))!;
        final bytes = await backend.read('k');
        final writer = bytes.length == bytesA.length ? 'a' : 'b';
        expect(info.size, bytes.length);
        expect(info.contentType, 'type/$writer');
        expect(info.metadata, {'writer': writer});
      },
      timeout: t(10),
    );

    test('a prefix delete asked for between the sidecar and the rename of a '
        'commit waits for it, and leaves no metadata file behind', () async {
      final disk = HoldingDisk();
      final backend = fileSystemBackendWithSeams('/store', os: disk);
      final held = disk.holdNextRename(_bodyTempRename);
      final write = backend.write(
        'k',
        _bytes(40, 1),
        const WriteOptions(contentType: 'type/a', metadata: {'writer': 'a'}),
      );
      await held.reached.boundedStep(_bound, 'the held call reaches its hold');
      var deleted = false;
      final delete = backend.deletePrefix('k').then((_) => deleted = true);
      await fileSystemBackendQueued(backend, 'k', 1).boundedStep(
        _bound,
        'the delete takes its place in the key queue behind the write',
      );
      expect(deleted, isFalse, reason: 'the delete waits for the commit');
      expect(
        await backend.exists('k'),
        isFalse,
        reason: 'neither the commit nor the delete has committed yet',
      );
      held.release();
      await Future.wait([write, delete])
          .boundedStep(_bound, 'every concurrent call finishes');

      expect(await backend.exists('k'), isFalse);
      expect(await disk.fileExists('/store/k.meta.json'), isFalse);
    }, timeout: t(10));

    test('a write of the source asked for while a move waits to rename commits '
        'after the move', () async {
      final disk = HoldingDisk();
      final backend = fileSystemBackendWithSeams('/store', os: disk);
      await backend.write(
        'a',
        _bytes(40, 1),
        const WriteOptions(contentType: 'type/a'),
      );
      final held = disk.holdNextRename((from, to) => from == '/store/a');
      final move = backend.move('a', 'b');
      await held.reached.boundedStep(_bound, 'the held call reaches its hold');
      var written = false;
      final write = backend
          .write('a', _bytes(70, 2), const WriteOptions(contentType: 'type/b'))
          .then((_) => written = true);
      await fileSystemBackendQueued(backend, 'a', 1).boundedStep(
        _bound,
        'the write takes its place in the key queue behind the move',
      );
      expect(written, isFalse, reason: 'the move holds its source');
      expect(
        await backend.read('a'),
        _bytes(40, 1),
        reason: 'the move has not happened and B has not overwritten a',
      );
      held.release();
      await Future.wait([move, write])
          .boundedStep(_bound, 'every concurrent call finishes');

      expect(await backend.read('b'), _bytes(40, 1));
      expect((await backend.head('b'))!.contentType, 'type/a');
      expect(await backend.read('a'), _bytes(70, 2));
      expect((await backend.head('a'))!.contentType, 'type/b');
    }, timeout: t(10));

    test('a prefix delete on a disk that refuses to delete an open file leaves '
        'the temp of a write that is filling to its writer, which lands '
        'whole', () async {
      final backend = fileSystemBackendWithSeams(
        '/store',
        os: _OpenTempsStayDisk(),
      );
      await backend.write('photos/old', _bytes(10, 1));
      final bytes = Uint8List.fromList([..._bytes(40, 2), ..._bytes(40, 2)]);
      final write = StreamedWrite(
        backend,
        'photos/one',
        bytes,
        type: 'type/a',
        metadata: const {},
        reportsProgress: true,
      );
      await write.feedFirstHalf();

      await backend
          .deletePrefix('photos/')
          .boundedStep(_bound, 'the prefix delete finishes');
      expect(await backend.exists('photos/old'), isFalse);

      expect(await write.finish(), isNull);
      expect(await backend.read('photos/one'), bytes);
      expect((await backend.list('photos/')).map((o) => o.key).toList(), [
        'photos/one',
      ]);
    }, timeout: t(10));
  });
}
