/// Operations on one key at the same time over the filesystem: the shared
/// battery over a real folder and over the volatile disk, under the
/// encryption layer, and the commit orders the battery cannot make by itself.
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:cellar/cellar_lowlevel.dart'
    show EncryptedBackend, WriteOptions;
import 'package:cellar/src/backends/file_system/file_system_backend_native.dart';
import 'package:test/test.dart';

import '../../batteries/same_key_battery.dart';
import '../../harness/fake_encryptor.dart';
import '../../harness/faulty_backend.dart';
import '../../harness/hold.dart';
import '../../harness/same_key_stacks.dart';
import '../../harness/temp_dir.dart';
import '../../harness/volatile_file_system.dart';

const _bound = Duration(seconds: 10);

/// A [VolatileFileSystem] that holds a rename, or the next file delete, until
/// the test releases it.
final class _HoldingDisk extends VolatileFileSystem {
  Hold? _rename;
  bool Function(String from, String to)? _renameMatches;
  Hold? _delete;

  /// Holds the first rename for which [matches] is true.
  Hold holdNextRename(bool Function(String from, String to) matches) {
    _renameMatches = matches;
    return _rename = Hold();
  }

  /// Holds the next [deleteFile] or [deleteFolder].
  Hold holdNextDelete() => _delete = Hold();

  Future<void> _holdDelete() async {
    final hold = _delete;
    if (hold != null) {
      _delete = null;
      await hold.arrive();
    }
  }

  @override
  Future<void> deleteFolder(String path, {required bool recursive}) async {
    await _holdDelete();
    await super.deleteFolder(path, recursive: recursive);
  }

  @override
  Future<void> renameOver(String fromPath, String toPath) async {
    final hold = _rename;
    if (hold != null && _renameMatches!(fromPath, toPath)) {
      _rename = null;
      await hold.arrive();
    }
    await super.renameOver(fromPath, toPath);
  }

  @override
  Future<void> deleteFile(String path) async {
    await _holdDelete();
    await super.deleteFile(path);
  }
}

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

void main() {
  late Directory tempRoot;
  var counter = 0;
  setUpAll(() async => tempRoot = await makeTempDir('same_key_fs_'));
  tearDownAll(() async {
    try {
      await tempRoot.delete(recursive: true);
    } on FileSystemException {
      // Best-effort cleanup of a scratch folder.
    }
  });

  SameKeyStack realFolder({bool encrypted = false}) {
    final base = '${tempRoot.path}/${counter++}';
    final files = FileSystemBackend(base);
    final faulty = FaultyBackend(files);
    return (
      backend: encrypted
          ? EncryptedBackend(
              inner: faulty,
              encryptor: FakeEncryptor(
                streamChunkSize: sameKeyEncryptionChunkSize,
              ),
              keyResolver: const FixedKeyResolver('same-key'),
            )
          : files,
      checkResidue: () => _noWriteTempIn(_pathsInFolder(base)),
      holdNextUpdateMetadata: encrypted ? faulty.holdNextUpdateMetadata : null,
      holdNextRangeRead: encrypted ? faulty.holdNextReadRange : null,
      holdNextDeletePrefix: null,
    );
  }

  SameKeyStack volatileDisk() {
    final base = '/volatile/${counter++}';
    final disk = _HoldingDisk();
    return (
      backend: FileSystemBackend(base, os: disk),
      checkResidue: () => _noWriteTempIn(_pathsOnDisk(disk, base)),
      holdNextUpdateMetadata: null,
      holdNextRangeRead: null,
      holdNextDeletePrefix: disk.holdNextDelete,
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
    'EncryptedBackend over FileSystemBackend',
    () => realFolder(encrypted: true),
    serialisesStreams: true,
    holdsMetadataStep: true,
    holdsRangeRead: true,
    encrypts: true,
  );

  test(
    'two writes of one key with different metadata leave the metadata of the '
    'body that is there, whichever renames last',
    () async {
      final disk = _HoldingDisk();
      final backend = FileSystemBackend('/store', os: disk);
      final bytesA = _bytes(40, 1);
      final bytesB = _bytes(70, 2);
      final held = disk.holdNextRename(_bodyTempRename);
      final a = backend.write(
        'k',
        bytesA,
        const WriteOptions(contentType: 'type/a', metadata: {'writer': 'a'}),
      );
      await held.reached.timeout(_bound);
      final b = backend.write(
        'k',
        bytesB,
        const WriteOptions(contentType: 'type/b', metadata: {'writer': 'b'}),
      );
      // Without a queue B commits whole here, while A waits to rename.
      for (var i = 0; i < 50; i++) {
        await Future<void>.delayed(Duration.zero);
      }
      held.release();
      await Future.wait([a, b]).timeout(_bound);

      final info = (await backend.head('k'))!;
      final bytes = await backend.read('k');
      final writer = bytes.length == bytesA.length ? 'a' : 'b';
      expect(info.size, bytes.length);
      expect(info.contentType, 'type/$writer');
      expect(info.metadata, {'writer': writer});
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  test('a prefix delete asked for between the sidecar and the rename of a '
      'commit waits for it, and leaves no metadata file behind', () async {
    final disk = _HoldingDisk();
    final backend = FileSystemBackend('/store', os: disk);
    final held = disk.holdNextRename(_bodyTempRename);
    final write = backend.write(
      'k',
      _bytes(40, 1),
      const WriteOptions(contentType: 'type/a', metadata: {'writer': 'a'}),
    );
    await held.reached.timeout(_bound);
    var deleted = false;
    final delete = backend.deletePrefix('k').then((_) => deleted = true);
    for (var i = 0; i < 50; i++) {
      await Future<void>.delayed(Duration.zero);
    }
    expect(deleted, isFalse, reason: 'the delete waits for the commit');
    held.release();
    await Future.wait([write, delete]).timeout(_bound);

    expect(await backend.exists('k'), isFalse);
    expect(await disk.fileExists('/store/k.meta.json'), isFalse);
  }, timeout: const Timeout(Duration(seconds: 30)));

  test('a write of the source asked for while a move waits to rename commits '
      'after the move', () async {
    final disk = _HoldingDisk();
    final backend = FileSystemBackend('/store', os: disk);
    await backend.write(
      'a',
      _bytes(40, 1),
      const WriteOptions(contentType: 'type/a'),
    );
    final held = disk.holdNextRename((from, to) => from == '/store/a');
    final move = backend.move('a', 'b');
    await held.reached.timeout(_bound);
    var written = false;
    final write = backend
        .write('a', _bytes(70, 2), const WriteOptions(contentType: 'type/b'))
        .then((_) => written = true);
    for (var i = 0; i < 50; i++) {
      await Future<void>.delayed(Duration.zero);
    }
    expect(written, isFalse, reason: 'the move holds its source');
    held.release();
    await Future.wait([move, write]).timeout(_bound);

    expect(await backend.read('b'), _bytes(40, 1));
    expect((await backend.head('b'))!.contentType, 'type/a');
    expect(await backend.read('a'), _bytes(70, 2));
    expect((await backend.head('a'))!.contentType, 'type/b');
  }, timeout: const Timeout(Duration(seconds: 30)));

  test('a prefix delete on a disk that refuses to delete an open file leaves '
      'the temp of a write that is filling to its writer, which lands '
      'whole', () async {
    final backend = FileSystemBackend('/store', os: _OpenTempsStayDisk());
    await backend.write('photos/old', _bytes(10, 1));
    final feed = StreamController<List<int>>();
    final write = backend.writeStream('photos/one', feed.stream);
    feed.add(_bytes(40, 2));
    for (var i = 0; i < 50; i++) {
      await Future<void>.delayed(Duration.zero);
    }

    await backend.deletePrefix('photos/').timeout(_bound);
    expect(await backend.exists('photos/old'), isFalse);

    feed.add(_bytes(40, 2));
    await feed.close();
    await write.timeout(_bound);
    expect(await backend.read('photos/one'), _bytes(80, 2));
    expect((await backend.list('photos/')).map((o) => o.key).toList(), [
      'photos/one',
    ]);
  }, timeout: const Timeout(Duration(seconds: 30)));
}
