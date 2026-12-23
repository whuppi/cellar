/// The chain's repairs: a flush refused above the bucket stops the pass, a
/// folder of the chain that is gone fails the write, a bucket made again is
/// given its mark, owner and format again, and one flush covers what two did.
library;

import 'dart:io' show Directory, FileSystemException, OSError;
import 'dart:typed_data';

import 'package:cellar/backend.dart' show WriteError, WriteOptions;
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart'
    show FileSystemBackend, fileSystemBackendWithSeams;
import 'package:cellar/src/backends/file_system/os/file_system_os.dart'
    show AppleStoreFull, DefaultFileSystemOs, StoreLock, storeLockWait;
import 'package:cellar/src/contract/durability.dart' show Durability;
import 'package:test/test.dart';

import '../../harness/volatile_file_system.dart';
import 'folder_chain_battery.dart' show body, keptIn, open, sameBytes;

const String markPath = '/store/.cellar/format';
const String ownersPath = '/store/.cellar/owners';

/// A disk whose flush of a folder above `/root/store` fails with [code].
final class RefusingDisk extends VolatileFileSystem {
  RefusingDisk(this.code);

  final int code;

  @override
  Future<void> flush({
    required List<String> files,
    required List<String> folders,
    required Durability level,
  }) async {
    if (folders.any((folder) => folder == '/root' || folder == '/')) {
      throw FileSystemException(
        'flush refused',
        '/root',
        OSError('refused', code),
      );
    }
    return super.flush(files: files, folders: folders, level: level);
  }
}

/// A disk that removes [victim], with everything in it, right after the body
/// of `b/y` is renamed into place: the commit's flushes then find it gone.
final class RemovingDisk extends VolatileFileSystem {
  RemovingDisk(this.victim);

  final String victim;
  bool removed = false;

  @override
  Future<void> renameOver(String fromPath, String toPath) async {
    await super.renameOver(fromPath, toPath);
    if (!removed && toPath == '/store/b/y') {
      removed = true;
      await deleteFolder(victim, recursive: true);
    }
  }
}

/// A disk that records whether the owners folder had an entry when the first
/// body temp of `b` was written.
final class TempCheckDisk extends VolatileFileSystem {
  bool? ownerAtFirstTemp;

  @override
  Future<void> writeFile(String path, Uint8List bytes) async {
    if (path.startsWith('/store/b/') && ownerAtFirstTemp == null) {
      ownerAtFirstTemp = hasEntries(ownersPath);
    }
    return super.writeFile(path, bytes);
  }
}

/// A disk that counts its flush calls, and the calls that name the owners
/// folder.
final class CountingDisk extends VolatileFileSystem {
  /// Flush calls that name folders: the data flush of a temp names none.
  int folderFlushes = 0;
  int ownersFlushes = 0;

  @override
  Future<void> flush({
    required List<String> files,
    required List<String> folders,
    required Durability level,
  }) async {
    if (folders.isNotEmpty) folderFlushes++;
    if (folders.contains(ownersPath)) ownersFlushes++;
    return super.flush(files: files, folders: folders, level: level);
  }
}

/// The mark of a store that wrote `b/y` once, which every repaired store must
/// match.
Future<Uint8List> referenceMark() async {
  final disk = VolatileFileSystem();
  await open(disk).write('b/y', body);
  return disk.readFile(markPath);
}

/// A store holding `a/x`, whose base folder is then deleted under the live
/// instance, which writes `b/y`.
Future<(VolatileFileSystem, FileSystemBackend)> wipedBase({
  VolatileFileSystem? on,
}) async {
  final disk = on ?? VolatileFileSystem();
  final a = open(disk);
  await a.write('a/x', body);
  disk.settle();
  await disk.deleteFolder('/store', recursive: true);
  disk.settle();
  return (disk, a);
}

void registerFolderChainRepairTests() {
  group('folder chain repairs', () {
    test('a flush refused above the bucket by a listed number stops the pass; EIO fails the write', () async {
      for (final code in DefaultFileSystemOs.linuxFlushRefusals) {
        final disk = RefusingDisk(code)..settle();
        await open(disk, base: '/root/store').write('b/x', body);
        final fresh = open(disk, base: '/root/store');
        expect(
          sameBytes(await fresh.read('b/x'), body),
          isTrue,
          reason: 'a write must return with its object after errno $code',
        );
      }
      final eio = RefusingDisk(5)..settle();
      await expectLater(
        open(eio, base: '/root/store').write('b/x', body),
        throwsA(isA<WriteError>()),
        reason: 'EIO above the bucket fails the write',
      );
    });

    test('the Apple and Linux classes each answer with their own numbers', () {
      expect(
        AppleStoreFull.appleFlushRefusals,
        containsAll([1, 13, 22, 30, 45, 102]),
      );
      expect(AppleStoreFull.appleFlushRefusals, isNot(contains(95)));
      expect(
        DefaultFileSystemOs.linuxFlushRefusals,
        containsAll([1, 13, 22, 30, 95]),
      );
      expect(DefaultFileSystemOs.linuxFlushRefusals, isNot(contains(45)));
      expect(AppleStoreFull.appleFlushRefusals, isNot(contains(5)));
      expect(DefaultFileSystemOs.linuxFlushRefusals, isNot(contains(5)));
    });

    test(
      'a real store in the temp folder at strict, whose chain reaches the root',
      () async {
        final root = await Directory.systemTemp.createTemp('cellar_chain_');
        try {
          final backend = fileSystemBackendWithSeams(
            '${root.path}/store',
            durability: Durability.strict,
          );
          addTearDown(backend.dispose);
          await backend.write('b/x', body);
          expect(sameBytes(await backend.read('b/x'), body), isTrue);
          await backend.dispose();
        } finally {
          await root.delete(recursive: true);
        }
      },
    );

    test(
      'a folder of the chain removed under the commit fails the write',
      () async {
        final disk = RemovingDisk('/store/b')..settle();
        await expectLater(
          open(disk).write('b/y', body),
          throwsA(isA<WriteError>()),
          reason:
              'the flush of a folder that is gone must fail, not say stored',
        );
      },
    );

    test('the base removed under the commit fails the write, and the next write repairs it', () async {
      final disk = RemovingDisk('/store')..settle();
      final a = open(disk);
      await expectLater(a.write('b/y', body), throwsA(isA<WriteError>()));
      await a.write('b/z', body);
      expect(
        disk.exists(markPath),
        isTrue,
        reason: 'the mark is written again',
      );
      expect(sameBytes(await open(disk).read('b/z'), body), isTrue);
    });

    test('(i) a bucket made again has its mark', () async {
      final (disk, a) = await wipedBase();
      await a.write('b/y', body);
      expect(
        disk.exists(markPath),
        isTrue,
        reason: 'the mark was not written again',
      );
    });

    test(
      '(ii) the owner file exists before the first temp of the write',
      () async {
        final disk = TempCheckDisk();
        final (_, a) = await wipedBase(on: disk);
        await a.write('b/y', body);
        expect(
          disk.ownerAtFirstTemp,
          isTrue,
          reason: 'the first temp was written with no owner file on the disk',
        );
      },
    );

    test('(iii) a new instance reads the object and the store of the current format', () async {
      final (disk, a) = await wipedBase();
      await a.write('b/y', body);
      expect(sameBytes(await open(disk).read('b/y'), body), isTrue);
      expect(
        sameBytes(await disk.readFile(markPath), await referenceMark()),
        isTrue,
        reason: 'the mark is not that of the current format',
      );
    });

    test('(iv) after a power cut at strict, the object and the mark hold in every state', () async {
      final (disk, a) = await wipedBase();
      await a.write('b/y', body);
      final mark = await referenceMark();
      var states = 0;
      var lost = 0;
      for (final state in disk.crashStates()) {
        states++;
        final markHeld =
            state.exists(markPath) &&
            sameBytes(await state.readFile(markPath), mark);
        final (_, objectLost) = await keptIn(state, 'b/y', body);
        if (!markHeld || objectLost > 0) lost++;
      }
      expect(
        lost,
        0,
        reason: '$lost of $states states lose the object or the mark',
      );
    });

    test('replaceMetadata flushes its folders once, the chain after the sidecar rename', () async {
      final disk = CountingDisk()..settle();
      final a = open(disk);
      await a.write('b/x', body, WriteOptions(metadata: {'k': 'v'}));
      disk.settle();
      final before = disk.folderFlushes;
      await a.replaceMetadata('b/x', metadata: {'m': '1'});
      expect(disk.folderFlushes - before, 1);
    });

    test(
      'takeOwnership makes one flush that carries the owner file and its chain',
      () async {
        final disk = CountingDisk()..settle();
        await open(disk).write('a/x', body);
        expect(disk.ownersFlushes, 1);
      },
    );

    test('clear releases no owner lock: a live owner keeps its file while clear runs', () async {
      final disk = LockLogDisk();
      final a = open(disk);
      await a.write('a/x', body);
      disk.events.clear();
      await a.clear();
      expect(
        disk.events.where(
          (e) => e.startsWith('release ') && e.contains('/owners/'),
        ),
        isEmpty,
        reason: 'clear gave up the owner lock: ${disk.events}',
      );
    });
  });
}

/// A disk that logs each owner-lock release.
final class LockLogDisk extends VolatileFileSystem {
  final List<String> events = [];

  @override
  Future<StoreLock> lockFile(
    String path, {
    Duration wait = storeLockWait,
    bool shared = false,
  }) async {
    final lock = await super.lockFile(path, wait: wait, shared: shared);
    return _LoggedLock(this, path, lock);
  }
}

final class _LoggedLock implements StoreLock {
  _LoggedLock(this._disk, this._path, this._inner);

  final LockLogDisk _disk;
  final String _path;
  final StoreLock _inner;

  @override
  Future<void> release() async {
    _disk.events.add('release $_path');
    await _inner.release();
  }
}
