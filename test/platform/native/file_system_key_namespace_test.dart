/// The rules of the key namespace over the filesystem: the substrate that
/// keeps an object's metadata, a write's temp file and a delete's tombstone in
/// files beside the objects, so a key can collide with them.
library;

import 'dart:io';

import 'package:cellar/cellar_lowlevel.dart'
    show ChunkedBackend, EncryptedBackend;
import 'package:cellar/src/backends/file_system/file_system_backend_native.dart';
import 'package:test/test.dart';

import '../../batteries/key_namespace_battery.dart';
import '../../harness/fake_encryptor.dart';
import '../../harness/temp_dir.dart';
import '../../harness/volatile_file_system.dart';

void main() {
  late Directory tempRoot;
  var counter = 0;
  setUpAll(() async => tempRoot = await makeTempDir('key_namespace_fs_'));
  tearDownAll(() async {
    try {
      await tempRoot.delete(recursive: true);
    } on FileSystemException {
      // Best-effort cleanup of a temp folder.
    }
  });

  runKeyNamespaceBattery(
    'FileSystemBackend',
    () => FileSystemBackend('${tempRoot.path}/${counter++}'),
    databaseFiles: true,
  );
  runKeyNamespaceBattery(
    'FileSystemBackend over VolatileFileSystem',
    () => FileSystemBackend('/volatile/${counter++}', os: VolatileFileSystem()),
    databaseFiles: true,
  );
  runKeyNamespaceBattery(
    'ChunkedBackend over FileSystemBackend',
    () => ChunkedBackend(
      backing: FileSystemBackend(
        '/volatile/${counter++}',
        os: VolatileFileSystem(),
      ),
    ),
  );
  runKeyNamespaceBattery(
    'EncryptedBackend over FileSystemBackend',
    () => EncryptedBackend(
      inner: FileSystemBackend(
        '/volatile/${counter++}',
        os: VolatileFileSystem(),
      ),
      encryptor: FakeEncryptor(),
      keyResolver: const FixedKeyResolver('namespace-key'),
    ),
  );
}
