// vm-only: builds FileSystemBackends over a real folder.
import 'dart:io';

import 'package:cellar/backend.dart' hide FileSystemBackend;
import 'package:cellar/src/backends/file_system/file_system_backend_native.dart';
import 'package:test/test.dart';

import '../batteries/stored_bytes_battery.dart';
import '../batteries/stored_total_model_battery.dart';
import 'fake_encryptor.dart';
import 'temp_dir.dart';

/// The encryption layer the stored-bytes tests of the filesystem put over a
/// backend.
EncryptedBackend storedBytesEncrypted(StorageBackend inner) => EncryptedBackend(
  inner: inner,
  encryptor: FakeEncryptor(streamChunkSize: 64),
  keyResolver: const FixedKeyResolver('stored-bytes'),
);

/// One mode of the stored total model over a real folder, plain or under the
/// encryption layer, with 20 seeds.
///
/// Every step of it waits on the disk, so the eight modes are eight test
/// files, which the runner runs side by side; in one file they ran one after
/// another and were most of the suite's time on Windows.
void runRealFolderModel({
  required bool encrypted,
  required int maxTouched,
  required bool enforceOnWrite,
}) {
  late Directory tempRoot;
  var counter = 0;
  setUpAll(() async => tempRoot = await makeTempDir('stored_total_fs_'));
  tearDownAll(() async {
    try {
      await tempRoot.delete(recursive: true);
    } on FileSystemException {
      // A failed delete is ignored: the folder is left in the temp area.
    }
  });

  FileSystemBackend realFolder() =>
      FileSystemBackend('${tempRoot.path}/${counter++}');

  runStoredTotalModelMode(
    encrypted
        ? 'EncryptedBackend over a real folder'
        : 'FileSystemBackend on a real folder',
    () => plainStack(
      encrypted ? storedBytesEncrypted(realFolder()) : realFolder(),
    ),
    seeds: 20,
    maxTouched: maxTouched,
    enforceOnWrite: enforceOnWrite,
  );
}
