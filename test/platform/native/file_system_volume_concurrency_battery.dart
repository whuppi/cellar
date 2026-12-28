/// A volume operation that runs long (a copy, a removal) holds no lock while it
/// runs, a copy in flight survives another instance opening, a copy that
/// ran past a day is swept, a source that vanishes meanwhile is a missing key,
/// and a volume deleted while its size is read has none.
library;

import 'dart:io' show FileSystemException, OSError;
import 'dart:typed_data';

import 'package:cellar/backend.dart' show VolumeHost;
import 'package:cellar/cellar.dart';
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:test/test.dart';

import '../../harness/hold.dart';
import '../../harness/step_log.dart';
import '../../harness/volatile_file_system.dart';

const _bound = Duration(seconds: 10);

Uint8List _bytes(int n, [int value = 4]) =>
    Uint8List.fromList(List.filled(n, value));

/// A disk that holds the rename of a staged copy into place, and can run an
/// action just before the first lock taken after a file was copied.
final class _Disk extends VolatileFileSystem {
  _Disk();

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
    bool shared = false,
  }) async {
    final action = beforeLockAfterCopy;
    if (action != null && locksHeldAtCopy.isNotEmpty) {
      beforeLockAfterCopy = null;
      await action();
    }
    return super.lockFile(path, wait: wait, shared: shared);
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

/// The engine's files of [_seed]. A copy also copies the marker.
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
        final a = fileSystemBackendWithSeams('/store', os: disk);
        await _seed(a, disk);
        final hold = disk.holdAdopt = Hold();

        final copy = a.capabilities.volumes!.copyTo(
          'db/a',
          a.capabilities.volumes!,
          'db/b',
        );
        await hold.reached.boundedStep(
          _bound,
          'the held call reaches its hold',
        );
        expect(await _entries(disk, '/store/.cellar/staging'), hasLength(1));

        final b = fileSystemBackendWithSeams('/store', os: disk);
        await b.capabilities.leftovers!.sweep().boundedStep(
          _bound,
          'the tombstone sweep finishes',
        );
        expect(
          await _entries(disk, '/store/.cellar/staging'),
          hasLength(1),
          reason: 'the sweep of another instance removed the copy being filled',
        );

        hold.release();
        await copy.boundedStep(_bound, 'the copy finishes');
        expect(await _sizes(disk, b, 'db/b'), _seeded);
        expect(await _entries(disk, '/store/.cellar/staging'), isEmpty);
      },
    );

    test('whose staged folder is gone fails with a WriteError for the '
        'destination key and leaves no volume there', () async {
      final disk = _Disk();
      final a = fileSystemBackendWithSeams('/store', os: disk);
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
      await hold.reached.boundedStep(_bound, 'the held call reaches its hold');
      for (final name in await _entries(disk, '/store/.cellar/staging')) {
        await disk.deleteFolder(
          '/store/.cellar/staging/$name',
          recursive: true,
        );
      }

      hold.release();
      await outcome.boundedStep(_bound, 'the outcome arrives');
      expect(await a.capabilities.volumes!.keys(''), ['db/a']);
    });
  });

  group('the sweep at open', () {
    test('removes what a delete left at once, and a staging folder only when '
        'its owner\'s lock is free', () async {
      final disk = _Disk();
      final backend = fileSystemBackendWithSeams('/store', os: disk);
      const deadOwner = '0000000000000001';
      const liveOwner = '0000000000000002';
      const dead = '${deadOwner}1111111111111111';
      const live = '${liveOwner}2222222222222222';
      await disk.createFolder('/store/.cellar/staging/$dead');
      await disk.writeFile('/store/.cellar/staging/$dead/f', _bytes(3));
      await disk.createFolder('/store/.cellar/staging/$live');
      await disk.writeFile('/store/.cellar/staging/$live/f', _bytes(3));
      // The dead owner's file is there and unlocked: the owner is gone.
      await disk.createFolder('/store/.cellar/owners');
      await disk.writeFile('/store/.cellar/owners/$deadOwner', _bytes(0));
      final lock = await disk.lockFile('/store/.cellar/owners/$liveOwner');
      addTearDown(lock.release);
      await disk.createFolder('/store/.cellar/trash/0000000000000002');
      disk.settle();

      await backend.capabilities.leftovers!.sweep();

      expect(await _entries(disk, '/store/.cellar/trash'), isEmpty);
      expect(await _entries(disk, '/store/.cellar/staging'), [live]);
    });
  });

  group('no lock but the instance\'s own owner lock is held across long work', () {
    test('delete removes the trash after it let go of the lock', () async {
      final disk = _Disk();
      final a = fileSystemBackendWithSeams('/store', os: disk);
      await _seed(a, disk);

      await a.capabilities.volumes!.delete('db/a');

      final owners = await _ownerLocks(disk, ['/store']);
      expect(disk.locksHeldAtRecursiveDelete, isNotEmpty);
      expect(disk.locksHeldAtRecursiveDelete, everyElement(owners));
      expect(await a.capabilities.volumes!.keys(''), isEmpty);
      expect(await _entries(disk, '/store/.cellar/trash'), isEmpty);
    });

    test(
      'copyTo fills its staging folder with no lock but its owner\'s held',
      () async {
        final disk = _Disk();
        final a = fileSystemBackendWithSeams('/store', os: disk);
        await _seed(a, disk);
        await a.capabilities.volumes!.copyTo(
          'db/a',
          a.capabilities.volumes!,
          'db/b',
        );
        // The owner's file is made at the copy's first temp and kept for life,
        // so it is listed once the copy has run.
        final owners = await _ownerLocks(disk, ['/store']);

        expect(disk.locksHeldAtCopy, hasLength(_seeded.length + 1));
        expect(disk.locksHeldAtCopy, everyElement(owners));
      },
    );

    group('a move between filesystems', () {
      late _Disk disk;
      late FileSystemBackend a;
      late FileSystemBackend b;
      late VolumeHost from;

      setUp(() async {
        disk = _Disk()..crossDevice = true;
        a = fileSystemBackendWithSeams('/a', os: disk);
        b = fileSystemBackendWithSeams('/b', os: disk);
        from = a.capabilities.volumes!;
        await _seed(a, disk);
      });

      test('copies, removes the source and clears the trash with no lock '
          'held', () async {
        await from.moveTo('db/a', b.capabilities.volumes!, 'db/b');

        final owners = await _ownerLocks(disk, ['/a', '/b']);
        expect(disk.locksHeldAtCopy, hasLength(_seeded.length + 1));
        expect(disk.locksHeldAtCopy, everyElement(owners));
        expect(disk.locksHeldAtRecursiveDelete, isNotEmpty);
        expect(disk.locksHeldAtRecursiveDelete, everyElement(owners));
        expect(await _sizes(disk, b, 'db/b'), _seeded);
        expect(await from.keys(''), isEmpty);
        expect(await _entries(disk, '/a/.cellar/trash'), isEmpty);
        expect(await _entries(disk, '/b/.cellar/staging'), isEmpty);
      });

      test('a source that changed incarnation meanwhile is VolumeInUseError, '
          'with the copy discarded', () async {
        // Another instance of the folder, since the first one is waiting for
        // its own lock.
        final other = fileSystemBackendWithSeams(
          '/a',
          os: disk,
        ).capabilities.volumes!;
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
      final a = fileSystemBackendWithSeams('/store', os: disk);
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

  group('a volume that is deleted while its size is read', () {
    for (final (moment, listed) in [
      ('before its folder is listed', false),
      ('after its folder is listed', true),
    ]) {
      // Runs [act] at that moment of the next size.
      void at(_Disk disk, Future<void> Function() act) {
        Future<void> hook(String path) async {
          if (!path.split('/').last.startsWith('.v')) return;
          disk
            ..beforeList = null
            ..afterList = null;
          await act();
        }

        if (listed) {
          disk.afterList = hook;
        } else {
          disk.beforeList = hook;
        }
      }

      test('$moment has no size, never 0', () async {
        final disk = _Disk();
        final volumes = fileSystemBackendWithSeams(
          '/store',
          os: disk,
        ).capabilities.volumes!;
        final volume = await volumes.create('k') as VolumeDirectory;
        await disk.writeFile('${volume.path}/data', _bytes(10));
        expect(await volumes.size('k'), 10);

        var deleted = false;
        at(disk, () async {
          await volumes.delete('k');
          deleted = true;
        });
        expect(await volumes.size('k'), isNull);
        expect(deleted, isTrue);
      });

      test('$moment and is made again has the size of the new one', () async {
        final disk = _Disk();
        final volumes = fileSystemBackendWithSeams(
          '/store',
          os: disk,
        ).capabilities.volumes!;
        final volume = await volumes.create('k') as VolumeDirectory;
        await disk.writeFile('${volume.path}/data', _bytes(10));

        var made = false;
        at(disk, () async {
          await volumes.delete('k');
          final next = await volumes.create('k') as VolumeDirectory;
          await disk.writeFile('${next.path}/data', _bytes(7));
          made = true;
        });
        expect(await volumes.size('k'), 7);
        expect(made, isTrue);
      });
    }
  });
}

/// The owner locks of the instances rooted at [roots]: the files of each root's
/// owners folder. Each instance holds exactly one, for its life.
Future<Set<String>> _ownerLocks(_Disk disk, List<String> roots) async {
  final owners = <String>{};
  for (final root in roots) {
    final folder = '$root/.cellar/owners';
    if (!await disk.folderExists(folder)) continue;
    await for (final entry in disk.listFolder(folder, recursive: false)) {
      if (entry.isFile) owners.add(entry.path);
    }
  }
  return owners;
}
