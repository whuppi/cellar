/// A move on the filesystem is a rename of the body: what it costs the disk,
/// and what it leaves behind.
library;

import 'dart:io' show Directory, File, FileSystemException;
import 'dart:typed_data';

import 'package:cellar/backend.dart'
    show ObjectNotFoundError, KeyConflictError, StorageScope, WriteOptions;
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:cellar/src/contract/durability.dart';
import 'package:test/test.dart';

import '../../harness/real_time.dart';
import '../../harness/temp_dir.dart';
import '../../harness/volatile_file_system.dart';

/// A disk that records the calls a move is made of.
class CountingDisk extends VolatileFileSystem {
  int copies = 0;
  final List<String> flushedFiles = [];
  final List<({String from, String to})> renames = [];

  @override
  Future<void> copyFile(String fromPath, String toPath) {
    copies++;
    return super.copyFile(fromPath, toPath);
  }

  @override
  Future<void> flush({
    required List<String> files,
    required List<String> folders,
    required Durability level,
  }) {
    flushedFiles.addAll(files);
    return super.flush(files: files, folders: folders, level: level);
  }

  @override
  Future<void> renameOver(String fromPath, String toPath) {
    renames.add((from: fromPath, to: toPath));
    return super.renameOver(fromPath, toPath);
  }

  void resetRecords() {
    copies = 0;
    flushedFiles.clear();
    renames.clear();
    resetCounts();
  }
}

/// A disk that runs [afterBodyRename] once, right after the rename of a body
/// returns: another writer's call between the rename and what follows it.
class PlantingDisk extends VolatileFileSystem {
  Future<void> Function()? afterBodyRename;

  @override
  Future<void> renameOver(String fromPath, String toPath) async {
    await super.renameOver(fromPath, toPath);
    final hook = afterBodyRename;
    if (hook != null && !toPath.endsWith('.meta.json')) {
      afterBodyRename = null;
      await hook();
    }
  }
}

Uint8List bytes(String text) => Uint8List.fromList(text.codeUnits);

bool isSidecarPath(String path) => path.contains('.meta.json');

/// The sidecar temps a disk saw: each one is renamed to a sidecar's name. A
/// temp carries no name of its file, so the rename is what tells it apart.
Set<String> sidecarTempsOf(CountingDisk disk) => {
  for (final rename in disk.renames)
    if (rename.to.endsWith('.meta.json')) rename.from,
};

void registerFileSystemMoveTests() {
  group('a move on a real folder', () {
    late Directory root;
    late FileSystemBackend backend;
    final opts = const WriteOptions(contentType: 'c/t', metadata: {'m': '1'});

    setUp(() async {
      root = await makeTempDir('move_fs_');
      backend = FileSystemBackend(root.path);
    });
    tearDown(() async {
      await backend.dispose();
      try {
        await root.delete(recursive: true);
      } on FileSystemException {
        // A failed delete is ignored: the folder is left in the temp area.
      }
    });

    /// Every file under the root, relative, sorted.
    List<String> files() => [
      for (final entity in root.listSync(recursive: true))
        if (entity is File)
          // In key form: Windows lists with backslashes.
          entity.path.substring(root.path.length + 1).replaceAll(r'\', '/'),
    ].where((path) => !path.startsWith('.cellar/')).toList()..sort();

    test('renames the body and its metadata, and leaves no file of the '
        'source', () async {
      await backend.write('a/src', bytes('payload'), opts);
      await backend.capabilities.mover!.move('a/src', 'b/dst');
      expect(await backend.read('b/dst'), bytes('payload'));
      final info = (await backend.head('b/dst'))!;
      expect(info.contentType, 'c/t');
      expect(info.metadata, {'m': '1'});
      expect(await backend.head('a/src'), isNull);
      expect(files(), ['b/dst', 'b/dst.meta.json']);
    });

    test('keeps the time the object was written', () async {
      await backend.write('src', bytes('payload'), opts);
      final written = (await backend.head('src'))!.lastModified;
      await clockMovesOn(
        const Duration(milliseconds: 25),
        so: 'the move sees a later modification time',
      );
      await backend.capabilities.mover!.move('src', 'dst');
      expect((await backend.head('dst'))!.lastModified, written);
    });

    test('replaces an object that has other metadata', () async {
      await backend.write('src', bytes('new'), opts);
      await backend.write(
        'dst',
        bytes('older bytes'),
        const WriteOptions(contentType: 'old/t', metadata: {'o': '2'}),
      );
      await backend.capabilities.mover!.move('src', 'dst');
      expect(await backend.read('dst'), bytes('new'));
      final info = (await backend.head('dst'))!;
      expect(info.contentType, 'c/t');
      expect(info.metadata, {'m': '1'});
      expect(files(), ['dst', 'dst.meta.json']);
    });

    test(
      'a source without metadata leaves a destination without any',
      () async {
        await backend.write('src', bytes('new'));
        await backend.write('dst', bytes('old'), opts);
        await backend.capabilities.mover!.move('src', 'dst');
        final info = (await backend.head('dst'))!;
        expect(info.contentType, isNull);
        expect(info.metadata, isEmpty);
        // The destination keeps its own sidecar, written by the move's commit
        // (every object has one); the source's sidecar went with the source.
        expect(files(), ['dst', 'dst.meta.json']);
      },
    );

    test('a destination below an object, and a destination that is the '
        'folder of an object, are refused with the source whole', () async {
      await backend.write('src', bytes('payload'), opts);
      await backend.write('x', bytes('x'));
      await backend.write('dir/z', bytes('z'));
      await expectLater(
        backend.capabilities.mover!.move('src', 'x/y'),
        throwsA(isA<KeyConflictError>()),
      );
      await expectLater(
        backend.capabilities.mover!.move('src', 'dir'),
        throwsA(isA<KeyConflictError>()),
      );
      expect(await backend.read('src'), bytes('payload'));
      final info = (await backend.head('src'))!;
      expect(info.contentType, 'c/t');
      expect(info.metadata, {'m': '1'});
      // Every object holds its sidecar: `dir/z`, `x` and `src` each have one.
      // The refused move adds nothing.
      expect(files(), [
        'dir/z',
        'dir/z.meta.json',
        'src',
        'src.meta.json',
        'x',
        'x.meta.json',
      ]);
    });

    test('a missing source throws ObjectNotFoundError and writes nothing', () {
      return expectLater(
        backend.capabilities.mover!.move('nope', 'dst'),
        throwsA(isA<ObjectNotFoundError>()),
      ).then((_) => expect(files(), isEmpty));
    });
  });

  group('a file another writer puts at the source name', () {
    test('right after the rename survives with its metadata, and is not '
        'taken for the moved file', () async {
      final disk = PlantingDisk();
      final backend = fileSystemBackendWithSeams('/store', os: disk);
      final other = fileSystemBackendWithSeams('/store', os: disk);
      await backend.write(
        'src',
        bytes('moved'),
        const WriteOptions(contentType: 'moved/t', metadata: {'m': '1'}),
      );
      // A writer that is not cellar takes none of its locks; one that is
      // would wait for the move to end, which the hook is part of.
      disk.afterBodyRename = () async {
        disk.ignoreLocks = true;
        try {
          await other.write(
            'src',
            bytes('another writer'),
            const WriteOptions(contentType: 'other/t', metadata: {'o': '2'}),
          );
        } finally {
          disk.ignoreLocks = false;
        }
      };

      await backend.capabilities.mover!.move('src', 'dst');

      expect(await backend.read('src'), bytes('another writer'));
      final kept = (await backend.head('src'))!;
      expect(kept.contentType, 'other/t');
      expect(kept.metadata, {'o': '2'});
      expect(await backend.read('dst'), bytes('moved'));
      final moved = (await backend.head('dst'))!;
      expect(moved.contentType, 'moved/t');
      expect(moved.metadata, {'m': '1'});
    });
  });

  group('the cost of a move', () {
    late CountingDisk disk;
    late StorageScope scope;
    setUp(() {
      disk = CountingDisk();
      scope = StorageScope(fileSystemBackendWithSeams('/store', os: disk));
    });

    test('an object with metadata reads, copies and flushes no body, and '
        'renames one body once', () async {
      await scope.write(
        'src',
        bytes('payload'),
        const WriteOptions(contentType: 'c/t', metadata: {'m': '1'}),
      );
      disk.resetRecords();

      await scope.move('src', 'dst');

      // The reads: the source's facts and its sidecar, the destination's
      // sidecar and facts, the source name after the rename (one read more
      // than a move that did not look), and the metadata file to delete. The
      // clock file is read twice: once for the commit's permission (its epoch,
      // under the stripes) and once for its tick (the counter), the table's two
      // for a move. The look at a folder is the bucket's, before its lock files
      // are taken. The source's
      // metadata file is looked at by its facts, which give its time to the
      // etag, not by whether it exists. The source's sidecar is read in one
      // prefix read (`readFilePrefix`), with no stat of it (its rev describes
      // the body), and the destination's whole (`readFile`).
      expect(disk.calls, {
        'statFile': 2,
        'fileExists': 3,
        'readFile': 2,
        'readFilePrefix': 1,
        'folderExists': 1,
      });
      expect(disk.calls['openRead'] ?? 0, 0, reason: 'openRead');
      expect(disk.copies, 0, reason: 'copyFile');
      final sidecars = sidecarTempsOf(disk);
      expect(
        disk.flushedFiles.where(
          (p) => !isSidecarPath(p) && !sidecars.contains(p),
        ),
        isEmpty,
        reason: 'flush of a body file',
      );
      expect(
        disk.renames.where(
          (r) => !isSidecarPath(r.from) && !sidecars.contains(r.from),
        ),
        hasLength(1),
        reason: 'renames of a body',
      );
    });

    test('a move is the two-file commit: the sidecar\'s temp, flush and rename, '
        'the body\'s rename, and the folders\' flushes, and nothing else', () async {
      await scope.write('src', bytes('payload'));
      disk.resetRecords();
      final before = disk.mutations;

      await scope.move('src', 'dst');

      // Derived from the calls the move makes. The reads: the bucket's clock
      // twice (the commit's permission and its tick: the table's two for a
      // move), and the source's sidecar, which the move reads for the entry it
      // carries (1, new: the source has a sidecar now). The look at a folder:
      // the bucket's, before its lock files are taken (1). The source's folder
      // is in the chain of the new key, so it is not looked at.
      expect(disk.calls, {
        'statFile': 2,
        'fileExists': 3,
        'readFile': 2,
        'readFilePrefix': 1,
        'folderExists': 1,
      });
      // Derived from the two-file commit, one mutation per call the fake counts
      // (a write is two: the truncate or create, then the data):
      //   5 as before: the destination's lock file, the folder check, the clock
      //     write, the body's rename, the commit's folder flush;
      //   +2 the sidecar's temp written; +1 its flush; +1 its rename over the
      //     sidecar; +1 its folder flushed; +1 the source's sidecar removed.
      //   +1 the chain of the new key flushed before the body's rename, which
      //     removes the source's name.
      // 5 + 6 + 1 = 12.
      expect(
        disk.mutations - before,
        12,
        reason:
            'the two-file commit: the lock, the clock write, the folder check, '
            'the chain flushed, '
            'the sidecar temp written, flushed, renamed and its folder flushed, '
            'the body renamed, the folders flushed, and the source sidecar '
            'removed',
      );
      // The sidecar's temp (its name is random) over the destination's sidecar,
      // then the body over the destination.
      expect(disk.renames, hasLength(2));
      expect(disk.renames.first.to, '/store/dst.meta.json');
      expect(disk.renames.first.from, startsWith('/store/.cellar_write.'));
      expect(disk.renames.last, (from: '/store/src', to: '/store/dst'));
      expect(disk.flushedFiles, hasLength(1));
      expect(disk.flushedFiles.single, disk.renames.first.from);
      expect(disk.copies, 0);
    });
  });
}
