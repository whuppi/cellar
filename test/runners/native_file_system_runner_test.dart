/// Runs every battery that needs a real folder, the operating system or the
/// VM's own isolates: the filesystem backend, its port, its crashes and its
/// volumes. What opens a store an earlier build wrote runs beside this file, in
/// native_earlier_stores_runner_test.dart. The platform-blind batteries run in native_runner_test.dart and
/// in real Chrome; these never compile for a browser.
library;

import 'dart:io';

import 'package:cellar/cellar.dart';
import 'package:test/test.dart';

import '../batteries/readme_encryption_claims_battery.dart';
import '../batteries/readme_samples_battery.dart';
import '../harness/temp_dir.dart';
import '../platform/native/volatile_fake_model_battery.dart';
import '../platform/native/ask_law_battery.dart';
import '../platform/native/bucket_folder_battery.dart';
import '../platform/native/bucket_place_battery.dart';
import '../platform/native/call_limit_battery.dart';
import '../platform/native/cellar_at_path_battery.dart';
import '../platform/native/chunk_process_native.dart';
import '../platform/native/chunk_two_instance_native.dart';
import '../platform/native/chunk_upgrade_battery.dart';
import '../platform/native/chunked_crash_battery.dart';
import '../platform/native/compat_cross_version_battery.dart';
import '../platform/native/compat_driver_native.dart';
import '../platform/native/compat_encryptor_battery.dart';
import '../platform/native/crc32_battery.dart';
import '../platform/native/encrypted_metadata_spec_battery.dart';
import '../platform/native/encryption_refusal_battery.dart';
import '../platform/native/file_system_move_checksum_battery.dart';
import '../platform/native/file_system_backend_battery.dart';
import '../platform/native/file_system_big_folder_battery.dart';
import '../platform/native/file_system_blocking_battery.dart';
import '../platform/native/file_system_checksum_battery.dart';
import '../platform/native/file_system_clock_version_battery.dart';
import '../platform/native/file_system_clock_reads_battery.dart';
import '../platform/native/file_system_clock_battery.dart';
import '../platform/native/file_system_conditions_battery.dart';
import '../platform/native/file_system_conformance_battery.dart';
import '../platform/native/file_system_delete_prefix_battery.dart';
import '../platform/native/file_system_door_battery.dart';
import '../platform/native/file_system_crc32_battery.dart';
import '../platform/native/file_system_dispose_battery.dart';
import '../platform/native/file_system_clear_crash_battery.dart';
import '../platform/native/file_system_names_etag_battery.dart';
import '../platform/native/file_system_move_time_battery.dart';
import '../platform/native/file_system_refused_sweep_battery.dart';
import '../platform/native/file_system_sweep_permission_battery.dart';
import '../platform/native/file_system_lost_owner_battery.dart';
import '../platform/native/file_system_copy_battery.dart';
import '../platform/native/file_system_materialize_name_battery.dart';
import '../platform/native/file_system_encrypted_one_commit_battery.dart';
import '../platform/native/file_system_sealed_objects_battery.dart';
import '../platform/native/file_system_enforce_on_write_battery.dart';
import '../platform/native/file_system_epoch_battery.dart';
import '../platform/native/file_system_errors_battery.dart';
import '../platform/native/file_system_every_call_battery.dart';
import '../platform/native/file_system_flush_battery.dart';
import '../platform/native/file_system_flush_calls_battery.dart';
import '../platform/native/file_system_folder_conflict_battery.dart';
import '../platform/native/file_system_folder_race_battery.dart';
import '../platform/native/file_system_foreign_files_battery.dart';
import '../platform/native/file_system_handle_battery.dart';
import '../platform/native/file_system_hearing_callbacks_battery.dart';
import '../platform/native/file_system_identity_battery.dart';
import '../platform/native/file_system_instance_battery.dart';
import '../platform/native/file_system_key_namespace_battery.dart';
import '../platform/native/file_system_kill_battery.dart';
import '../platform/native/file_system_later_build_battery.dart';
import '../platform/native/file_system_leftover_battery.dart';
import '../platform/native/file_system_lifecycle_battery.dart';
import '../platform/native/file_system_list_page_battery.dart';
import '../platform/native/file_system_liveness_battery.dart';
import '../platform/native/file_system_lock_battery.dart';
import '../platform/native/file_system_long_names_battery.dart';
import '../platform/native/file_system_mark_battery.dart';
import '../platform/native/file_system_migrations_battery.dart';
import '../platform/native/file_system_move_battery.dart';
import '../platform/native/file_system_move_crash_battery.dart';
import '../platform/native/file_system_neighbour_battery.dart';
import '../platform/native/file_system_order_battery.dart';
import '../platform/native/file_system_os_battery.dart';
import '../platform/native/file_system_other_writers_battery.dart';
import '../platform/native/file_system_partial_state_battery.dart';
import '../platform/native/file_system_own_folders_battery.dart';
import '../platform/native/file_system_paths_battery.dart';
import '../platform/native/file_system_persistence_battery.dart';
import '../platform/native/file_system_power_cut_battery.dart';
import '../platform/native/file_system_quirks_battery.dart';
import '../platform/native/file_system_record_rewrite_battery.dart';
import '../platform/native/file_system_refusal_battery.dart';
import '../platform/native/file_system_reserved_folder_battery.dart';
import '../platform/native/file_system_restore_battery.dart';
import '../platform/native/file_system_same_key_battery.dart';
import '../platform/native/file_system_sealed_move_crash_battery.dart';
import '../platform/native/file_system_sidecar_battery.dart';
import '../platform/native/file_system_slices_battery.dart';
import '../platform/native/file_system_spec_battery.dart';
import '../platform/native/file_system_state_battery.dart';
import '../platform/native/file_system_stored_bytes_battery.dart';
import '../platform/native/file_system_stranger_battery.dart';
import '../platform/native/file_system_tie_battery.dart';
import '../platform/native/file_system_two_instances_battery.dart';
import '../platform/native/file_system_undecodable_names_battery.dart';
import '../platform/native/file_system_vanish_battery.dart';
import '../platform/native/file_system_vanished_file_battery.dart';
import '../platform/native/file_system_version_battery.dart';
import '../platform/native/file_system_volume_bulk_battery.dart';
import '../platform/native/file_system_volume_concurrency_battery.dart';
import '../platform/native/file_system_volume_crash_battery.dart';
import '../platform/native/file_system_volume_links_battery.dart';
import '../platform/native/file_system_volume_marker_battery.dart';
import '../platform/native/file_system_volume_names_battery.dart';
import '../platform/native/file_system_volumes_battery.dart';
import '../platform/native/format_1_reserved_names_battery.dart';
import '../platform/native/file_system_walk_battery.dart';
import '../platform/native/file_system_write_temp_battery.dart';
import '../platform/native/folder_chain_battery.dart';
import '../platform/native/folder_chain_repair_battery.dart';
import '../platform/native/folding_disk_battery.dart';
import '../platform/native/frozen_strings_battery.dart';
import '../platform/native/grouped_flush_battery.dart';
import '../platform/native/held_locks_battery.dart';
import '../platform/native/kept_names_os_battery.dart';
import '../platform/native/key_length_file_system_battery.dart';
import '../platform/native/key_locks_battery.dart';
import '../platform/native/key_names_battery.dart';
import '../platform/native/later_minor_file_system_battery.dart';
import '../platform/native/list_not_found_battery.dart';
import '../platform/native/lock_file_battery.dart';
import '../platform/native/locked_files_battery.dart';
import '../platform/native/materialize_behavior_battery.dart';
import '../platform/native/native_io_battery.dart';
import '../platform/native/one_off_states_battery.dart';
import '../platform/native/owner_temps_battery.dart';
import '../platform/native/pack_native_battery.dart';
import '../platform/native/path_too_long_battery.dart';
import '../platform/native/plaintext_handles_battery.dart';
import '../platform/native/posix_flush_battery.dart';
import '../platform/native/sidecar_battery.dart';
import '../platform/native/record_of_body_battery.dart';
import '../platform/native/soak_oracle_battery.dart';
import '../platform/native/unix_ffi/zlib_crc32_battery.dart';
import '../platform/native/volatile_file_system_battery.dart';
import '../platform/native/win32_ffi/win32_structs_battery.dart';
import '../platform/native/windows_pending_folder_battery.dart';
import '../platform/native/windows_refusals_battery.dart';
import '../platform/native/windows_api_path_battery.dart';
import '../platform/native/windows_lock_battery.dart';
import '../platform/native/windows_names_battery.dart';
import '../platform/native/windows_separators_battery.dart';

void main() {
  registerCompatFileSystemTests();
  registerPackNativeTests();
  registerCompatCrossVersionTests();
  registerCompatEncryptorTests();
  registerLaterMinorFileSystemTests();
  registerAskLawNativeTests();
  runChunkUpgradeTests();
  registerChunkFolderTwoInstanceTests();
  registerChunkProcessTests();
  registerCellarAtPathTests();
  registerCrc32Tests();
  registerFileSystemBackendTests();
  registerFileSystemClockTests();
  registerFileSystemConditionsTests();
  registerFileSystemDamagedContentTests();
  registerFileSystemConformanceTests();
  registerFileSystemConformanceTests(windowsStyle: true);
  registerFileSystemDeletePrefixTests();
  registerFileSystemEncryptedOneCommitTests();
  registerFileSystemSealedObjectsTests();
  registerFileSystemSealedMoveCrashTests();
  runReadmeEncryptionClaimsBattery('Cellar on a real folder', () async {
    final root = await makeTempDir('cellar_readme_claims');
    addTearDown(() => root.delete(recursive: true));
    return (
      open:
          (
            Map<String, BucketConfig> buckets,
            CellarEncryption? encryption,
          ) async {
            final cellar = Cellar(
              name: 'app',
              roots: StorageRoots(
                persistent: '${root.path}/data',
                purgeable: '${root.path}/cache',
              ),
              buckets: buckets,
              defaultBucket: 'main',
              encryption: encryption,
            );
            await cellar.open();
            return cellar;
          },
      loseRecord: (String bucket, String key) =>
          File('${root.path}/data/app/$bucket/$key.meta.json').delete(),
    );
  });
  runReadmeOwnCellarBattery('a real folder', () async {
    final root = await makeTempDir('cellar_readme_samples');
    addTearDown(() => deleteTempDir(root));
    return StorageRoots(
      persistent: '${root.path}/data',
      purgeable: '${root.path}/cache',
    );
  });
  registerFileSystemEnforceOnWriteTests();
  registerFileSystemEpochTests();
  registerFileSystemCrc32Tests();
  registerZlibCrc32Tests();
  registerFileSystemDisposeTests();
  registerFileSystemClearCrashTests();
  registerFileSystemNamesEtagTests();
  registerFileSystemMoveTimeTests();
  registerFileSystemRefusedSweepTests();
  registerFileSystemSweepPermissionTests();
  registerFileSystemLostOwnerTests();
  registerFileSystemCopyTests();
  registerFileSystemMaterializeNameTests();
  registerFileSystemErrorsTests();
  registerFileSystemEveryCallTests();
  registerFileSystemFlushTests();
  registerFileSystemFlushCallsTests();
  registerFileSystemChecksumTests();
  registerFileSystemForeignFilesTests();
  registerFileSystemHandleTests();
  registerFileSystemHearingCallbackTests();
  registerFileSystemKeyNamespaceTests();
  registerKeyNamesTests();
  registerOneOffStatesTests();
  registerFoldingDiskTests();
  registerFileSystemKillTests();
  registerFileSystemLaterBuildTests();
  registerFileSystemLeftoverTests();
  registerFileSystemLifecycleTests();
  registerHelperIsolateTests();
  registerFileSystemListPageTests();
  registerFileSystemListPageTests(windowsStyle: true);
  registerFileSystemLockTests();
  registerKeyLocksTests();
  registerLockFileTests();
  registerHeldLocksTests();
  registerWindowsLockTests();
  registerFileSystemMarkTests();
  registerFileSystemMigrationsTests();
  registerFileSystemSpecTests();
  registerFileSystemDoorTests();
  registerEncryptedMetadataSpecTests();
  registerFileSystemRefusalTests();
  registerEncryptionRefusalTests();
  registerFileSystemMoveTests();
  registerFileSystemClockReadTests();
  registerFileSystemMoveCrashTests();
  registerFileSystemOrderTests();
  registerFileSystemRecordRewriteTests();
  registerFileSystemOsTests();
  registerWin32StructTests();
  registerWindowsPendingFolderTests();
  registerWindowsRefusalTests();
  registerFileSystemOtherWritersTests();
  registerFileSystemPartialStateTests();
  registerFileSystemPersistenceTests();
  registerFileSystemPowerCutTests();
  registerVolatileFileSystemBattery();
  registerFolderChainTests();
  registerFolderChainRepairTests();
  registerChunkedCrashTests();
  registerFileSystemQuirksTests();
  registerFileSystemReservedFolderTests();
  registerFileSystemSameKeyTests();
  registerFileSystemSidecarTests();
  registerFileSystemStateTests();
  registerFileSystemStoredBytesTests();
  registerFileSystemTwoInstancesTests();
  registerFileSystemNeighbourTests();
  registerFileSystemFolderRaceTests();
  registerFileSystemFolderConflictTests();
  registerFileSystemVanishedFileTests();
  registerKeptNamesOsTests();
  runOwnerTempsBattery();
  runOwnerTempsBattery(windowsStyle: true);
  registerFileSystemMoveChecksumTests();
  registerFileSystemClockVersionTests();
  registerFileSystemIdentityTests();
  registerFileSystemLivenessTests();
  registerFileSystemInstanceTests();
  registerFileSystemRestoreTests();
  registerFileSystemRestoreTests(windowsStyle: true);
  registerFileSystemTieTests();
  registerSoakOracleTests();
  registerFileSystemVersionTests();
  registerFileSystemStrangerTests();
  registerFileSystemVolumeBulkTests();
  registerFileSystemVolumeConcurrencyTests();
  registerFileSystemVolumeCrashTests();
  registerFileSystemVolumeLinksTests();
  registerFileSystemVolumeMarkerTests();
  registerFileSystemOwnFoldersTests();
  registerFileSystemUndecodableNamesTests();
  registerFormat1ReservedNamesTests();
  registerFileSystemVolumesTests();
  registerFileSystemVolumesTests(windowsStyle: true);
  registerFileSystemWalkTests();
  registerFileSystemVanishTests();
  registerFileSystemBigFolderTests();
  registerFileSystemBlockingTests();
  registerFileSystemSlicesTests();
  registerFileSystemWriteTempTests();
  registerFileSystemLongNamesTests();
  registerBucketFolderTests();
  registerBucketPlaceTests();
  registerLockedFilesTests();
  registerRecordOfBodyTests();
  registerTransferredFileTests();
  registerKeyLengthFileSystemTests();
  registerWindowsApiPathTests();
  registerPathTooLongTests();
  registerListNotFoundTests();
  registerFileSystemPathsTests();
  registerCapitalsPathTests();
  registerFileSystemVolumeNamesTests();
  registerFrozenStringsTests();
  registerMaterializeBehaviorTests();
  registerPlaintextHandlesTests();
  registerWindowsNameTests();
  registerPosixFlushTests();
  registerGroupedFlushTests();
  registerCallLimitTests();
  registerSidecarTests();
  registerVolatileFileSystemTests();
  registerWindowsSeparatorsTests();
}

/// A store of its own in a temp folder, which goes after the store is disposed.
