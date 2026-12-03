/// The full StorageBackend contract over the REAL filesystem — the one
/// conformance run that needs a disk, so it lives in platform/native
/// instead of the runners — and again over the in-memory
/// VolatileFileSystem, which proves the FileSystemOs port carries every
/// operation the backend performs.
library;

import 'dart:io';

import 'package:cellar/src/backends/file_system/file_system_backend_native.dart';
import 'package:test/test.dart';

import '../../batteries/conformance_battery.dart';
import '../../harness/temp_dir.dart';
import '../../harness/volatile_file_system.dart';

void main() {
  late Directory tempRoot;
  var counter = 0;
  setUpAll(() async => tempRoot = await makeTempDir('conformance_fs_'));
  tearDownAll(() async {
    try {
      await tempRoot.delete(recursive: true);
    } on FileSystemException {
      // Best-effort cleanup; a leaked temp dir is the OS's problem, not
      // a test failure.
    }
  });

  runStorageBackendConformance(
    'FileSystemBackend',
    create: () => FileSystemBackend('${tempRoot.path}/${counter++}'),
    supportsMaterialize: true,
  );

  runStorageBackendConformance(
    'FileSystemBackend over VolatileFileSystem',
    create: () =>
        FileSystemBackend('/volatile/${counter++}', os: VolatileFileSystem()),
    supportsMaterialize: true,
  );
}
