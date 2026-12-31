/// The filesystem batteries a phone runs: the file-system batteries of
/// test/platform/native that need only a folder and the real OS, and the
/// StorageBackend contract over a [FileSystemBackend] whose stores live in a
/// folder the app owns. The phone suite in example_flutter/integration_test
/// calls this with the app's support folder.
library;

import 'dart:io';

import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:test/test.dart';

import '../batteries/conformance_battery.dart';
import '../platform/native/compat_driver_native.dart';
import '../platform/native/crc32_battery.dart';
import '../platform/native/encrypted_metadata_spec_battery.dart';
import '../platform/native/file_system_backend_battery.dart';
import '../platform/native/file_system_blocking_battery.dart';
import '../platform/native/file_system_crc32_battery.dart';
import '../platform/native/file_system_dispose_battery.dart';
import '../platform/native/file_system_encrypted_one_commit_battery.dart';
import '../platform/native/file_system_sealed_objects_battery.dart';
import '../platform/native/file_system_enforce_on_write_battery.dart';
import '../platform/native/file_system_epoch_battery.dart';
import '../platform/native/file_system_later_build_battery.dart';
import '../platform/native/file_system_lifecycle_battery.dart';
import '../platform/native/file_system_lock_battery.dart';
import '../platform/native/file_system_mark_battery.dart';
import '../platform/native/file_system_partial_state_battery.dart';
import '../platform/native/file_system_persistence_battery.dart';
import '../platform/native/file_system_spec_battery.dart';
import '../platform/native/file_system_state_battery.dart';
import '../platform/native/file_system_stranger_battery.dart';
import '../platform/native/grouped_flush_battery.dart';
import '../platform/native/key_locks_battery.dart';
import '../platform/native/lock_file_battery.dart';
import '../platform/native/posix_flush_battery.dart';
import '../platform/native/sidecar_battery.dart';
import '../platform/native/unix_ffi/zlib_crc32_battery.dart';

/// Registers the device's file-system batteries. The contract runs over a
/// filesystem store in [folder]: each check gets a store of its own under it,
/// and the folder is removed once the checks end. The batteries below take no
/// folder of their own; they make their temp folders as the VM run does.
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
      create: (_) => tracked(FileSystemBackend('${root.path}/${counter++}')),
      supportsMaterialize: true,
      // A device gives a test no way to take a file away from its reader.
      canDamage: false,
    );
  });

  registerCompatFileSystemTests();
  registerCrc32Tests();
  registerEncryptedMetadataSpecTests();
  registerFileSystemBackendTests();
  registerFileSystemBlockingTests();
  registerFileSystemCrc32Tests();
  registerZlibCrc32Tests();
  registerFileSystemDisposeTests();
  registerFileSystemEncryptedOneCommitTests();
  registerFileSystemSealedObjectsTests();
  registerFileSystemEnforceOnWriteTests();
  registerFileSystemEpochTests();
  registerFileSystemLaterBuildTests();
  registerFileSystemLifecycleTests();
  // A phone has no compiler and starts no program of ours, so the compiled
  // program of held_locks_battery.dart, which proves that no lock is let go
  // early, runs on the computers alone.
  registerFileSystemLockTests();
  registerKeyLocksTests();
  registerLockFileTests();
  registerFileSystemMarkTests();
  registerFileSystemPartialStateTests();
  registerFileSystemPersistenceTests();
  registerFileSystemSpecTests();
  registerFileSystemStateTests();
  registerFileSystemStrangerTests();
  registerPosixFlushTests();
  registerGroupedFlushTests();
  registerSidecarTests();
}
