/// The filesystem batteries a phone runs: the StorageBackend contract over a
/// [FileSystemBackend] whose stores live in a folder the app owns. The phone
/// suite in example_flutter/integration_test calls this with the app's support
/// folder, so the contract runs on the device's own disk.
library;

import 'dart:io';

import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:test/test.dart';

import '../batteries/conformance_battery.dart';

/// Registers the contract over a filesystem store in [folder]. [folder] is a
/// folder the app owns; the batteries make their stores under a folder of
/// their own inside it and remove that folder when they end.
void registerDeviceFileSystemBatteries(String folder) {
  group('StorageBackend conformance on the device disk', () {
    final root = Directory('$folder/device-conformance');
    var counter = 0;
    setUpAll(() async {
      if (await root.exists()) await root.delete(recursive: true);
      await root.create(recursive: true);
    });
    tearDownAll(() async {
      if (await root.exists()) await root.delete(recursive: true);
    });

    FileSystemBackend tracked(FileSystemBackend backend) {
      addTearDown(backend.dispose);
      return backend;
    }

    runStorageBackendConformance(
      'FileSystemBackend on the device',
      create: () => tracked(FileSystemBackend('${root.path}/${counter++}')),
      supportsMaterialize: true,
    );
  });
}
