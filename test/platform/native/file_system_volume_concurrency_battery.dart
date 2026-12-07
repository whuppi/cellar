/// A volume operation that runs long (a copy, a removal) holds no lock while it
/// runs, a copy in flight survives another instance opening, a copy that
/// ran past a day is swept, and a source that vanishes meanwhile is a missing
/// key.
library;

import 'dart:io' show FileSystemException, OSError;
import 'dart:typed_data';

import 'package:cellar/cellar.dart';
import 'package:cellar/cellar_lowlevel.dart' show VolumeHost;
import 'package:cellar/src/backends/file_system/file_system_backend_native.dart';
import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:test/test.dart';

import '../../harness/hold.dart';
import '../../harness/volatile_file_system.dart';

const _bound = Duration(seconds: 10);

Uint8List _bytes(int n, [int value = 4]) =>
    Uint8List.fromList(List.filled(n, value));

/// A disk that holds the rename of a staged copy into place, and can run an
/// action just before the first lock taken after a file was copied.
final class _Disk extends VolatileFileSystem {
  _Disk({super.now});

  Hold? holdAdopt;
  Future<void> Function()? beforeLockAfterCopy;
  bool crossDevice = false;

  @override
  Future<void> renameFolder(String fromPath, String toPath) async {
    final held = holdAdopt;
    if (held != null && fromPath.contains('/staging/')) {
      holdAdopt = null;
      await held.arrive();
    }
    if (crossDevice &&
        fromPath.contains('/volumes/') &&
        toPath.contains('/volumes/')) {
      throw FileSystemException(
        'cross-device',
        fromPath,
        const OSError('Invalid cross-device link', 18),
      );
    }
    await super.renameFolder(fromPath, toPath);
  }

  @override
  Future<StoreLock> lockFile(
    String path, {
    Duration wait = storeLockWait,
  }) async {
    final action = beforeLockAfterCopy;
    if (action != null && locksHeldAtCopy.isNotEmpty) {
      beforeLockAfterCopy = null;
      await action();
    }
    return super.lockFile(path, wait: wait);
  }
}

/// Makes the volume `db/a` of [backend] hold two files, one nested.
Future<void> _seed(FileSystemBackend backend, VolatileFileSystem disk) async {
  final volume =
      await backend.capabilities.volumes!.create('db/a') as VolumeDirectory;
  await disk.createFolder('${volume.path}/sub');
  await disk.writeFile('${volume.path}/data', _bytes(10));
  await disk.writeFile('${volume.path}/sub/wal', _bytes(6, 5));
  disk.settle();
}

/// The files of the volume at [key] on [backend], by path below it, with
/// their sizes.
Future<Map<String, int>> _sizes(
  VolatileFileSystem disk,
  FileSystemBackend backend,
  String key,
) async {
  final volume =
      await backend.capabilities.volumes!.create(key) as VolumeDirectory;
  return {
    await for (final entry in disk.listFolder(volume.path, recursive: true))
      if (entry.isFile)
        entry.path.substring(volume.path.length): (await disk.readFile(
          entry.path,
        )).length,
  };
}

const _seeded = {'/data': 10, '/sub/wal': 6};

Future<List<String>> _entries(VolatileFileSystem disk, String folder) async =>
    await disk.folderExists(folder)
    ? [
        await for (final e in disk.listFolder(folder, recursive: false))
          e.path.split('/').last,
      ]
    : const [];

void registerFileSystemVolumeConcurrencyTests() {
  group('a copy in flight', () {
    test(
      'survives another instance opening while it waits to commit',
      () async {
        final disk = _Disk();
        final a = FileSystemBackend('/store', os: disk);
        await _seed(a, disk);
        final hold = disk.holdAdopt = Hold();

        final copy = a.capabilities.volumes!.copyTo(
          'db/a',
          a.capabilities.volumes!,
          'db/b',
        );
        await hold.reached.timeout(_bound);
        expect(await _entries(disk, '/store/.cellar/staging'), hasLength(1));

        final b = FileSystemBackend('/store', os: disk);
        await b.sweepTombstones().timeout(_bound);
        expect(
          await _entries(disk, '/store/.cellar/staging'),
          hasLength(1),
          reason: 'the sweep of another instance removed the copy being filled',
        );

        hold.release();
        await copy.timeout(_bound);
        expect(await _sizes(disk, b, 'db/b'), _seeded);
        expect(await _entries(disk, '/store/.cellar/staging'), isEmpty);
      },
    );

    test('whose staged folder is gone fails with a WriteError for the '
        'destination key and leaves no volume there', () async {
      final disk = _Disk();
      final a = FileSystemBackend('/store', os: disk);
      await _seed(a, disk);
      final hold = disk.holdAdopt = Hold();
      final copy = a.capabilities.volumes!.copyTo(
        'db/a',
        a.capabilities.volumes!,
        'db/b',
      );
      final outcome = expectLater(
        copy,
        throwsA(isA<WriteError>().having((e) => e.key, 'key', 'db/b')),
      );
      await hold.reached.timeout(_bound);
      for (final name in await _entries(disk, '/store/.cellar/staging')) {
        await disk.deleteFolder(
          '/store/.cellar/staging/$name',
          recursive: true,
        );
      }

      hold.release();
      await outcome.timeout(_bound);
      expect(await a.capabilities.volumes!.keys(''), ['db/a']);
    });
  });

  group('the sweep at open', () {
    test('removes what a delete left at once, and what a copy was filling '
        'only when it is a day old', () async {
      var clock = DateTime.utc(2026, 3, 1);
      final disk = _Disk(now: () => clock);
      final backend = FileSystemBackend('/store', os: disk);
      await disk.createFolder('/store/.cellar/staging/0000000000000001');
      await disk.writeFile(
        '/store/.cellar/staging/0000000000000001/f',
        _bytes(3),
      );
      await disk.createFolder('/store/.cellar/trash/0000000000000002');
      disk.settle();

      clock = clock.add(const Duration(days: 2));
      await disk.createFolder('/store/.cellar/staging/0000000000000003');
      disk.settle();

      await backend.sweepTombstones();

      expect(await _entries(disk, '/store/.cellar/trash'), isEmpty);
      expect(await _entries(disk, '/store/.cellar/staging'), [
        '0000000000000003',
      ]);
    });
  });

  group('no lock is held across long work', () {
    test('delete removes the trash after it let go of the lock', () async {
      final disk = _Disk();
      final a = FileSystemBackend('/store', os: disk);
      await _seed(a, disk);

      await a.capabilities.volumes!.delete('db/a');

      expect(disk.locksHeldAtRecursiveDelete, isNotEmpty);
      expect(disk.locksHeldAtRecursiveDelete, everyElement(0));
      expect(await a.capabilities.volumes!.keys(''), isEmpty);
      expect(await _entries(disk, '/store/.cellar/trash'), isEmpty);
    });

    test('copyTo fills its staging folder with no lock held', () async {
      final disk = _Disk();
      final a = FileSystemBackend('/store', os: disk);
      await _seed(a, disk);

      await a.capabilities.volumes!.copyTo(
        'db/a',
        a.capabilities.volumes!,
        'db/b',
      );

      expect(disk.locksHeldAtCopy, hasLength(2));
      expect(disk.locksHeldAtCopy, everyElement(0));
    });

    group('a move between filesystems', () {
      late _Disk disk;
      late FileSystemBackend a;
      late FileSystemBackend b;
      late VolumeHost from;

      setUp(() async {
        disk = _Disk()..crossDevice = true;
        a = FileSystemBackend('/a', os: disk);
        b = FileSystemBackend('/b', os: disk);
        from = a.capabilities.volumes!;
        await _seed(a, disk);
      });

      test('copies, removes the source and clears the trash with no lock '
          'held', () async {
        await from.moveTo('db/a', b.capabilities.volumes!, 'db/b');

        expect(disk.locksHeldAtCopy, hasLength(2));
        expect(disk.locksHeldAtCopy, everyElement(0));
        expect(disk.locksHeldAtRecursiveDelete, isNotEmpty);
        expect(disk.locksHeldAtRecursiveDelete, everyElement(0));
        expect(await _sizes(disk, b, 'db/b'), _seeded);
        expect(await from.keys(''), isEmpty);
        expect(await _entries(disk, '/a/.cellar/trash'), isEmpty);
        expect(await _entries(disk, '/b/.cellar/staging'), isEmpty);
      });

      test('a source that changed incarnation meanwhile is VolumeInUseError, '
          'with the copy discarded', () async {
        // Another instance of the folder, since the first one is waiting for
        // its own lock.
        final other = FileSystemBackend('/a', os: disk).capabilities.volumes!;
        disk.beforeLockAfterCopy = () async {
          await other.delete('db/a');
          await other.create('db/a');
        };

        await expectLater(
          from.moveTo('db/a', b.capabilities.volumes!, 'db/b'),
          throwsA(
            isA<VolumeInUseError>().having((e) => e.keys, 'keys', ['db/a']),
          ),
        );

        expect(await b.capabilities.volumes!.keys(''), isEmpty);
        expect(await _entries(disk, '/b/.cellar/staging'), isEmpty);
        expect(await from.keys(''), ['db/a']);
      });
    });
  });

  group('a source that vanishes during a copy', () {
    test('is a ObjectNotFoundError and leaves no staging folder', () async {
      final disk = _Disk();
      final a = FileSystemBackend('/store', os: disk);
      await _seed(a, disk);
      var deleted = false;
      disk.onCopyFile = (from, to) async {
        if (deleted) return;
        deleted = true;
        await a.capabilities.volumes!.delete('db/a');
      };

      await expectLater(
        a.capabilities.volumes!.copyTo('db/a', a.capabilities.volumes!, 'db/b'),
        throwsA(isA<ObjectNotFoundError>().having((e) => e.key, 'key', 'db/a')),
      );

      expect(await _entries(disk, '/store/.cellar/staging'), isEmpty);
      expect(await a.capabilities.volumes!.keys(''), isEmpty);
    });
  });
}
