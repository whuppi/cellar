/// The two-instance battery of the chunk layer over two real file-system
/// backends on one folder. VM only.
library;

import 'package:cellar/backend.dart' show StorageError;
import 'package:cellar/src/backends/file_system/file_system_backend_native.dart';
import 'package:cellar/src/decorators/chunked_upgrade/chunked_backend_upgrade.dart'
    show ChunkedBackendUpgrade, chunkedBackendUpgradeDrained;
import 'package:test/test.dart';

import '../../batteries/chunk_drain_race_battery.dart'
    show GatedStore, writeOldTwoChunks;
import '../../batteries/chunk_two_instance_battery.dart';
import '../../batteries/chunk_window_battery.dart';
import '../../harness/in_memory_backend.dart';
import '../../harness/temp_dir.dart';
import '../../harness/timeouts.dart';
import '../../harness/volatile_file_system.dart';

/// Two file-system backends on one folder for each instance: the old store and
/// the current store of an instance are two objects of that folder, so the
/// locks are the folder's own lock files.
Future<TwoStores> _folderStores() async {
  final root = await makeTempDir('chunk_two_');
  final dir = root.path;
  final firstOld = FileSystemBackend(dir);
  final secondOld = FileSystemBackend(dir);
  final firstCurrent = GatedStore(FileSystemBackend(dir));
  final secondCurrent = GatedStore(FileSystemBackend(dir));
  return (
    oldFirst: firstOld,
    currentFirst: firstCurrent,
    oldSecond: secondOld,
    currentSecond: secondCurrent,
    gates: [firstCurrent, secondCurrent],
    close: () async {
      await firstOld.dispose();
      await secondOld.dispose();
      await firstCurrent.inner.dispose();
      await secondCurrent.inner.dispose();
      await root.delete(recursive: true);
    },
  );
}

/// The old object and the current store as two objects of one folder, the
/// object refusing to move.
Future<ChunkRecordStores> _folderRecordStores() async {
  final root = await makeTempDir('chunk_records_');
  final old = FileSystemBackend(root.path);
  final current = GatedStore(FileSystemBackend(root.path))..refuseWrites = true;
  return (
    old: old,
    current: current,
    base: 'k',
    close: () async {
      await old.dispose();
      await current.inner.dispose();
      await root.delete(recursive: true);
    },
  );
}

/// The two-instance battery over a real folder, and a copy of an old object
/// onto a real folder, whose stream the folder's writeStream reads as list
/// chunks.
void registerChunkFolderTwoInstanceTests() {
  runChunkRecordNames('two objects of one folder', _folderRecordStores);
  runChunkTwoInstanceBattery('a real folder', _folderStores);
  group('an old object whose lock file cannot be made', () {
    /// The old object is written first, then the disk is broken by [fail], and
    /// only then the instance starts: its drain must find no lock file it can
    /// reuse, so every lock take meets the broken disk.
    Future<ChunkedBackendUpgrade> upgradeOn(
      VolatileFileSystem disk,
      void Function(VolatileFileSystem disk) fail,
    ) async {
      final old = fileSystemBackendWithSeams('/store', os: disk);
      await writeOldTwoChunks(old, 'k', 0);
      fail(disk);
      final up = ChunkedBackendUpgrade(
        oldStore: old,
        current: GatedStore(InMemoryBackend())..refuseWrites = true,
      );
      await chunkedBackendUpgradeDrained(up);
      return up;
    }

    void checkReads(void Function(VolatileFileSystem disk) fail) {
      test('the object is read, ranged and streamed whole, and a delete fails '
          'with a store error that changes nothing', () async {
        final disk = VolatileFileSystem();
        final up = await upgradeOn(disk, fail);
        expect(await up.read('k'), [1, 2, 3, 4]);
        expect(await up.readRange('k', start: 1, length: 2), [2, 3]);
        expect(await up.readStream('k').expand((chunk) => chunk).toList(), [
          1,
          2,
          3,
          4,
        ]);
        await expectLater(up.delete('k'), throwsA(isA<StorageError>()));
        expect(await up.read('k'), [1, 2, 3, 4]);
        await up.dispose();
      }, timeout: t(30));
    }

    checkReads((disk) {
      disk.readOnly = true;
    });
    checkReads((disk) {
      disk.refusesNewFiles = true;
    });
  });
  test('a copy of an old object onto a real folder reads its bytes', () async {
    final root = await makeTempDir('chunk_copy_');
    final folder = FileSystemBackend(root.path);
    final gate = GatedStore(FileSystemBackend(root.path))..refuseWrites = true;
    try {
      await writeOldTwoChunks(folder, 'k', 0);
      final up = ChunkedBackendUpgrade(oldStore: folder, current: gate);
      await chunkedBackendUpgradeDrained(up);
      gate.refuseWrites = false;
      await up.copy('k', 'k2');
      expect(await up.read('k2'), [1, 2, 3, 4]);
      expect(await up.read('k'), [1, 2, 3, 4]);
      await up.dispose();
    } finally {
      await folder.dispose();
      await gate.inner.dispose();
      await root.delete(recursive: true);
    }
  });
}
