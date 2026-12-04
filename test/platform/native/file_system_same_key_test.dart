/// Operations on one key at the same time over the filesystem: the shared
/// battery over a real folder and over the volatile disk, under the
/// encryption layer, and the one commit order the battery cannot make by
/// itself.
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
import '../../harness/temp_dir.dart';
import '../../harness/volatile_file_system.dart';

/// A [VolatileFileSystem] that holds the first rename of a write temp onto an
/// object's path (not onto a metadata file) until the test releases it.
final class _HoldingDisk extends VolatileFileSystem {
  final Completer<void> _reached = Completer<void>();
  final Completer<void> _release = Completer<void>();
  bool _taken = false;

  Future<void> get reached => _reached.future;

  void release() => _release.complete();

  @override
  Future<void> renameOver(String fromPath, String toPath) async {
    if (!_taken &&
        fromPath.contains(FileSystemBackend.writeTempSuffix) &&
        !toPath.endsWith('.meta.json')) {
      _taken = true;
      _reached.complete();
      await _release.future;
    }
    await super.renameOver(fromPath, toPath);
  }
}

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
              encryptor: FakeEncryptor(),
              keyResolver: const FixedKeyResolver('same-key'),
            )
          : files,
      checkResidue: () => _noWriteTempIn(_pathsInFolder(base)),
      holdNextUpdateMetadata: encrypted ? faulty.holdNextUpdateMetadata : null,
    );
  }

  SameKeyStack volatileDisk() {
    final base = '/volatile/${counter++}';
    final disk = VolatileFileSystem();
    return (
      backend: FileSystemBackend(base, os: disk),
      checkResidue: () => _noWriteTempIn(_pathsOnDisk(disk, base)),
      holdNextUpdateMetadata: null,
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
  );
  runSameKeyBattery(
    'EncryptedBackend over FileSystemBackend',
    () => realFolder(encrypted: true),
    serialisesStreams: true,
    rangeReadsSurviveOverwrite: false,
    holdsMetadataStep: true,
  );

  test(
    'two writes of one key with different metadata leave the metadata of the '
    'body that is there, whichever renames last',
    () async {
      final disk = _HoldingDisk();
      final backend = FileSystemBackend('/store', os: disk);
      final bytesA = Uint8List.fromList(List.filled(40, 1));
      final bytesB = Uint8List.fromList(List.filled(70, 2));
      final a = backend.write(
        'k',
        bytesA,
        const WriteOptions(contentType: 'type/a', metadata: {'writer': 'a'}),
      );
      await disk.reached.timeout(const Duration(seconds: 10));
      final b = backend.write(
        'k',
        bytesB,
        const WriteOptions(contentType: 'type/b', metadata: {'writer': 'b'}),
      );
      // Without a queue B commits whole here, while A waits to rename.
      for (var i = 0; i < 50; i++) {
        await Future<void>.delayed(Duration.zero);
      }
      disk.release();
      await Future.wait([a, b]).timeout(const Duration(seconds: 10));

      final info = (await backend.head('k'))!;
      final bytes = await backend.read('k');
      final writer = bytes.length == bytesA.length ? 'a' : 'b';
      expect(info.size, bytes.length);
      expect(info.contentType, 'type/$writer');
      expect(info.metadata, {'writer': writer});
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );
}
