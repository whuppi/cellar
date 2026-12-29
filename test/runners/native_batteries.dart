/// The batteries every native VM runner registers: the platform-blind
/// contract, feature and store batteries that run on the VM and on a
/// phone. The VM runner in native_runner_test.dart and the app in
/// example_flutter/integration_test/ both call registerNativeBatteries, so the
/// list lives here once.
library;

import 'dart:typed_data';

import 'package:cellar/backend.dart' hide FileSystemBackend;
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:cellar/src/format/specs/part_store/format_1_0.dart'
    show partStoreObjectRecord1_0;
import 'package:cellar/src/rules/key_validation.dart'
    show isReservedRecordName, isStateKey;

import '../batteries/age_stamp_battery.dart';
import '../batteries/ask_law_battery.dart';
import '../batteries/asks_battery.dart';
import '../batteries/blocking_battery.dart';
import '../batteries/broken_fakes_battery.dart';
import '../batteries/crc32_forms_battery.dart';
import '../batteries/in_turns_battery.dart';
import '../batteries/pause_battery.dart';
import '../batteries/longest_block_battery.dart';
import '../batteries/callbacks_battery.dart';
import '../batteries/capability_law_battery.dart';
import '../batteries/cellar_battery.dart';
import '../batteries/cellar_dispose_open_battery.dart';
import '../batteries/cellar_names_stamp_battery.dart';
import '../batteries/changes_battery.dart';
import '../batteries/checksum_battery.dart';
import '../batteries/checksum_cellar_battery.dart';
import '../batteries/chunk_drain_race_battery.dart';
import '../batteries/chunk_guard_battery.dart';
import '../batteries/chunk_pin_battery.dart';
import '../batteries/chunk_random_battery.dart';
import '../batteries/chunk_removal_battery.dart';
import '../batteries/chunk_rung_battery.dart';
import '../batteries/chunk_short_body_battery.dart';
import '../batteries/chunk_two_instance_battery.dart';
import '../batteries/chunk_unchecked_copy_battery.dart';
import '../batteries/chunk_window_battery.dart';
import '../batteries/compat_driver_battery.dart';
import '../batteries/conditions_battery.dart';
import '../batteries/conflicting_pair_battery.dart';
import '../batteries/conformance_battery.dart';
import '../batteries/core_battery.dart';
import '../batteries/damaged_record_battery.dart';
import '../batteries/encrypted_battery.dart';
import '../batteries/encrypted_geometry_battery.dart';
import '../batteries/encryption_asked_battery.dart';
import '../batteries/encryption_types_battery.dart';
import '../batteries/plaintext_left_battery.dart';
import '../batteries/seal_cipher_battery.dart';
import '../batteries/seal_format_battery.dart';
import '../batteries/sealed_move_time_battery.dart';
import '../batteries/sealed_objects_battery.dart';
import '../batteries/encryption_mark_clear_battery.dart';
import '../batteries/header_read_battery.dart';
import '../batteries/locked_battery.dart';
import '../batteries/encrypted_one_commit_battery.dart';
import '../batteries/chunk_buffer_battery.dart';
import '../batteries/chunk_drain_blocking_battery.dart';
import '../batteries/etagless_judgment_battery.dart';
import '../batteries/event_loop_battery.dart';
import '../batteries/eviction_order_battery.dart';
import '../batteries/eviction_order_model_battery.dart';
import '../batteries/fake_time_battery.dart';
import '../batteries/hostile_record_battery.dart';
import '../batteries/idb_dump_codec_battery.dart';
import '../batteries/jump_battery.dart';
import '../batteries/key_hash_battery.dart';
import '../batteries/key_length_battery.dart';
import '../batteries/key_namespace_battery.dart';
import '../batteries/key_queue_battery.dart';
import '../batteries/layer_sweep_dispose_battery.dart';
import '../batteries/lifecycle_battery.dart';
import '../batteries/list_contract_battery.dart';
import '../batteries/list_page_keys_battery.dart';
import '../batteries/move_bucket_battery.dart';
import '../batteries/move_prefix_battery.dart';
import '../batteries/move_time_battery.dart';
import '../batteries/later_minor_cellar_state_battery.dart';
import '../batteries/later_minor_encryption_battery.dart';
import '../batteries/later_minor_part_store_battery.dart';
import '../batteries/own_key_battery.dart';
import '../batteries/pack_battery.dart';
import '../batteries/same_key_battery.dart';
import '../batteries/own_records_battery.dart';
import '../batteries/part_store_battery.dart';
import '../batteries/part_store_faults_battery.dart';
import '../batteries/part_store_moves_battery.dart';
import '../batteries/part_store_ranges_battery.dart';
import '../batteries/part_store_seal_battery.dart';
import '../batteries/persistence_battery.dart';
import '../batteries/rethrow_battery.dart';
import '../batteries/rev_law_battery.dart';
import '../batteries/scope_battery.dart';
import '../batteries/stack_battery.dart';
import '../batteries/state_record_battery.dart';
import '../batteries/state_scope_battery.dart';
import '../batteries/store_access_battery.dart';
import '../batteries/stored_bytes_battery.dart';
import '../batteries/stored_total_model_battery.dart';
import '../batteries/stream_ownership_battery.dart';
import '../batteries/testing_library_battery.dart';
import '../batteries/gate_refusal_battery.dart';
import '../batteries/move_rewriting_battery.dart';
import '../batteries/readme_encryption_claims_battery.dart';
import '../batteries/readme_samples_battery.dart';
import '../batteries/sealed_layer_battery.dart';
import '../batteries/sealed_transfers_battery.dart';
import '../batteries/shared_pieces_battery.dart';
import '../batteries/trusted_now_battery.dart';
import '../batteries/stream_error_place_battery.dart';
import '../batteries/two_writers_battery.dart';
import '../batteries/walk_battery.dart';
import '../batteries/whole_number_battery.dart';
import '../format/binary_layout_battery.dart';
import '../format/door_battery.dart';
import '../format/file_system_names_battery.dart';
import '../format/name_check_battery.dart';
import '../format/part_store_spec_battery.dart';
import '../format/record_build_battery.dart';
import '../format/store_validator_battery.dart';
import '../harness/damageable_store.dart';
import '../harness/checksum_stacks.dart';
import '../harness/in_memory_backend.dart';
import '../harness/key_length_stacks.dart';
import '../harness/part_stacks.dart';
import '../harness/same_key_stacks.dart';
import '../harness/shuffled_walk_backend.dart';
import '../harness/volatile_file_system.dart';
import '../platform/native/compat_driver_native.dart';
import '../harness/forwarding_part_store.dart';
import '../harness/test_encryption.dart';

void registerNativeBatteries() {
  runPureKeyLengthBatteries();
  runKeyLengthBattery(
    'FileSystemBackend on the volatile disk',
    (_) async => keyLengthStackOf(
      fileSystemBackendWithSeams('/store', os: VolatileFileSystem()),
    ),
  );
  runKeyLengthBattery(
    'EncryptedBackend over FileSystemBackend',
    (bucket) async => keyLengthStackOf(
      encryptedOver(
        fileSystemBackendWithSeams('/store', os: VolatileFileSystem()),
        bucket: bucket,
      ),
    ),
  );
  // ── The contract, over every pure backend ──
  runStorageBackendConformance(
    'InMemoryBackend',
    create: (_) => InMemoryBackend(),
  );
  runRevLaw('InMemoryBackend', InMemoryBackend.new);
  runMoveRewritingBattery('InMemoryBackend', InMemoryBackend.new);
  runCellarNamesStampBattery('InMemoryBackend', InMemoryBackend.new);
  runSealedMoveTimeBattery();
  runRevLaw('PartStoreBackend', () => partStoreBackend(partSize: 1024));
  runRevLaw(
    'FileSystemBackend',
    () => fileSystemBackendWithSeams('/rev', os: VolatileFileSystem()),
  );
  for (final limit in [1024, 400 * 1024, 1024 * 1024]) {
    runStorageBackendConformance(
      'PartStoreBackend on a capped fake of $limit bytes',
      create: (_) => damageableBackend(
        damageablePartStore(partSize: limit, maxValueBytes: limit),
      ),
    );
  }
  runStorageBackendConformance(
    'a ForwardingBackend that adds nothing',
    create: (_) => AddsNothing(InMemoryBackend()),
  );
  runStorageBackendConformance(
    'EncryptedBackend over InMemory',
    create: (bucket) => damageableEncrypted(InMemoryBackend(), bucket: bucket),
  );

  // ── What each stack declares, and what a scope does without it ──
  runCapabilityLaw(
    'InMemoryBackend',
    InMemoryBackend.new,
    offers: {'mover', 'storedBytes', 'conditions', 'ageStamps'},
  );
  runCapabilityLaw(
    'PartStoreBackend over MemoryPartStore',
    partStoreBackend,
    offers: {
      'mover',
      'storedBytes',
      'conditions',
      'verifier',
      'ageStamps',
      'clearer',
    },
  );
  runCapabilityLaw(
    'PartStoreBackend over a store that checks no conditions',
    () => partStoreBackend(conditions: false),
    offers: {'mover', 'storedBytes', 'verifier', 'clearer'},
  );
  runCapabilityLaw(
    'EncryptedBackend over InMemory',
    () => encryptedOver(InMemoryBackend()),
    offers: {'mover', 'storedBytes', 'conditions', 'encryption', 'ageStamps'},
  );

  // ── The feature batteries ──
  runTestingLibraryBattery();
  runGateRefusalBattery();
  runSharedPiecesBattery();
  runBrokenFakesBattery();
  runListPageKeysBattery();
  runFakeTimeBattery();
  runCoreBattery();
  runCallbacksBattery();
  runChunkBufferBattery();
  runEventLoopBattery();
  runCrc32FormsBattery();
  runLongestBlockBattery();
  runPartStoreBlockingBattery();
  runPartStoreAsksBattery();
  runLoopAsksBattery();
  runStreamOwnershipBattery('PartStoreBackend', partStoreOfTurns);
  runOldStoreAsksBattery();
  runInTurnsBattery();
  runPartStorePauseBattery();
  runRethrowBattery();
  runWholeNumberBattery();
  runChunkRungBattery();
  runChunkDrainInMemoryBattery();
  runPlaintextLeftBattery();
  runChunkUncheckedCopyBattery();
  registerChunkShortBodyBattery();
  runChunkDrainRaceBattery();
  runChunkRemovalBattery();
  runChunkMemoryLockBatteries();
  runChunkRandomBattery();
  runChunkGuardBattery();
  runChunkPinBattery();
  runChunkWindowBattery();
  runKeyHashBattery();
  runKeyQueueBattery();
  runPureSameKeyBatteries();
  runChecksumCellarBattery();
  for (final stack in pureChecksumStacks) {
    runChecksumBattery(stack.label, stack.create, encrypts: stack.encrypts);
  }
  runPureStoredBytesBatteries();
  runPureStoredTotalModelBatteries(seeds: 20);
  runTwoWritersBattery('FileSystemBackend', () {
    final disk = VolatileFileSystem();
    final a = fileSystemBackendWithSeams('/store', os: disk);
    final b = fileSystemBackendWithSeams('/store', os: disk);
    return (
      a: a,
      b: b,
      close: () async {
        await a.dispose();
        await b.dispose();
      },
    );
  }, seeds: 10);
  runPartStoreBattery();
  registerPartStoreSpecTests();
  registerPartStoreMovesBattery();
  registerPartStoreFaultsBattery();
  registerPartStoreRangesBattery();
  registerPartStoreSealBattery();
  registerLaterMinorEncryptionTests();
  registerLaterMinorPartStoreTests();
  registerLaterMinorCellarStateTests();
  registerPackTests();
  registerIdbDumpCodecTests();
  registerCompatSharedTests(
    selection: () async => compatSeedsFromEnvironment(),
    replay: (seed) =>
        'CELLAR_COMPAT_SEEDS=$seed dart test '
        'test/runners/native_runner_test.dart -n compat',
  );
  registerStoreValidatorTests();
  registerRecordBuildTests();
  registerNameCheckTests();
  registerFileSystemNamesTests();
  registerDoorTests();
  registerBinaryLayoutTests();
  runSameKeyChunkBattery('over MemoryPartStore');
  runScopeBattery();
  runEncryptedBattery();
  runEncryptedGeometryBattery();
  runEncryptionTypesBattery();
  runSealCipherBattery();
  runSealFormatBattery();
  for (final (name, create) in <(String, SealedStore Function())>[
    ('InMemoryBackend', () => (store: InMemoryBackend(), close: () async {})),
    (
      'PartStoreBackend over MemoryPartStore',
      () => (store: partStoreBackend(partSize: 1024), close: () async {}),
    ),
  ]) {
    runSealedObjectsBattery(name, create);
    runSealedLayerBattery(name, create);
    runSealedTransfersBattery(name, create);
  }
  runSealedRecordRoomBattery();
  runReadmeEncryptionLayerClaims();
  runReadmeSamplesBattery();
  runEncryptedOneCommitBattery(
    'InMemoryBackend',
    () => (store: InMemoryBackend(), close: () async {}),
  );
  runEncryptedOneCommitBattery(
    'PartStoreBackend over MemoryPartStore',
    () => (store: partStoreBackend(partSize: 1024), close: () async {}),
  );
  runCellarBattery();
  runEncryptionMarkClearBattery();
  registerLockedTests();
  runHeaderReadBattery('InMemoryBackend', InMemoryBackend.new);
  runHeaderReadBattery(
    'PartStoreBackend over MemoryPartStore',
    () => partStoreBackend(partSize: 1024),
  );
  runCellarDisposeOpenBattery();
  runLayerSweepDisposeBattery();
  runStoreAccessBattery();
  runChangesBattery();
  runLifecycleBattery();
  runTrustedNowBattery();
  runAgeStampBattery();
  runJumpBattery('InMemoryBackend', InMemoryBackend.new);
  runJumpBattery(
    'PartStoreBackend over MemoryPartStore',
    () => partStoreBackend(partSize: 1024),
  );
  late InMemoryBackend encryptedJumpMemory;
  runJumpBattery(
    'EncryptedBackend over InMemory',
    () => encryptedOver(encryptedJumpMemory = InMemoryBackend()),
    closeInner: () => encryptedJumpMemory.dispose(),
  );
  runAskLawBattery();
  runWalkBattery('InMemoryBackend', (_) => InMemoryBackend());
  runWalkBattery('ShuffledWalkBackend', (_) => ShuffledWalkBackend());
  runWalkBattery(
    'PartStoreBackend over MemoryPartStore',
    (_) => partStoreBackend(partSize: 64),
  );
  runWalkBattery(
    'FileSystemBackend',
    (_) => fileSystemBackendWithSeams('/store', os: VolatileFileSystem()),
  );
  runWalkBattery(
    'EncryptedBackend over FileSystemBackend',
    (bucket) => encryptedOver(
      fileSystemBackendWithSeams('/store', os: VolatileFileSystem()),
      bucket: bucket,
    ),
  );
  runOwnKeyBattery('InMemoryBackend', InMemoryBackend.new);
  runOwnKeyBattery(
    'InMemoryBackend without conditions',
    () => InMemoryBackend(conditions: false),
  );
  runOwnKeyBattery(
    'PartStoreBackend over MemoryPartStore',
    () => partStoreBackend(partSize: 64),
  );
  runOwnKeyBattery(
    'PartStoreBackend over MemoryPartStore without conditions',
    () => partStoreBackend(partSize: 64, conditions: false),
  );
  runOwnKeyBattery(
    'FileSystemBackend',
    () => fileSystemBackendWithSeams('/store', os: VolatileFileSystem()),
    volumes: true,
  );
  runListContractBattery();
  runEvictionOrderBattery();
  runEvictionOrderModelBattery(seeds: 100);
  runPureStateScopeBatteries();
  runStateEncryptionBattery();
  runStateTimerBattery();
  runStateRecordBattery('InMemoryBackend', () {
    final memory = InMemoryBackend();
    return () => memory;
  }, fakeTime: true);
  runStateRecordBattery('PartStoreBackend over MemoryPartStore', () {
    final store = ForwardingPartStore.memory(maxValueBytes: 64 * 1024);
    return () => PartStoreBackend(store: store, partSize: 64);
  }, fakeTime: true);
  runStackBattery();
  runPersistenceBattery();
  runKeyNamespaceBattery('InMemoryBackend', (_) => InMemoryBackend());
  for (final encrypted in [false, true]) {
    final layer = encrypted ? 'EncryptedBackend over ' : '';
    runOwnRecordsBattery(
      '${layer}FileSystemBackend',
      () => fileSystemBackendWithSeams('/store', os: VolatileFileSystem()),
      encrypted: encrypted,
    );
    runOwnRecordsBattery(
      '${layer}PartStoreBackend',
      partStoreBackend,
      encrypted: encrypted,
    );
  }
  runMoveRewritingBattery(
    'PartStoreBackend over MemoryPartStore',
    () => partStoreBackend(partSize: 1024),
  );
  runCellarNamesStampBattery(
    'PartStoreBackend over MemoryPartStore',
    () => partStoreBackend(partSize: 1024),
  );
  runMoveTimeBattery('PartStoreBackend over MemoryPartStore', () {
    final store = ForwardingPartStore.memory(maxValueBytes: 256 * 1024);
    return (
      stack: PartStoreBackend(store: store, partSize: 64 * 1024),
      store: store,
      restamp: (String key, DateTime when) =>
          restampPartObject(store, key, when),
    );
  });
  runConditionsBattery(
    'InMemoryBackend',
    (_) =>
        ConditionsStack(backend: InMemoryBackend(), files: null, dispose: null),
    conditions: true,
  );
  runConditionsBattery(
    'InMemoryBackend without conditions',
    (_) => ConditionsStack(
      backend: InMemoryBackend(conditions: false),
      files: null,
      dispose: null,
    ),
    conditions: false,
  );
  runConditionsBattery(
    'PartStoreBackend over MemoryPartStore',
    (_) => ConditionsStack(
      backend: partStoreBackend(),
      files: null,
      dispose: null,
    ),
    conditions: true,
  );
  runConditionsBattery(
    'PartStoreBackend over MemoryPartStore without conditions',
    (_) => ConditionsStack(
      backend: partStoreBackend(conditions: false),
      files: null,
      dispose: null,
    ),
    conditions: false,
  );
  runConditionsBattery(
    'EncryptedBackend over InMemory',
    (bucket) => ConditionsStack(
      backend: encryptedOver(InMemoryBackend(), bucket: bucket),
      files: null,
      dispose: null,
    ),
    conditions: true,
  );
  runConditionsBattery(
    'EncryptedBackend over InMemory without conditions',
    (bucket) => ConditionsStack(
      backend: encryptedOver(
        InMemoryBackend(conditions: false),
        bucket: bucket,
      ),
      files: null,
      dispose: null,
    ),
    conditions: false,
  );
  runEncryptionAskedBattery(
    'InMemoryBackend',
    () => (backend: InMemoryBackend(), files: null),
  );
  runEncryptionAskedBattery(
    'PartStoreBackend over MemoryPartStore',
    () => (backend: partStoreBackend(), files: null),
  );
  runEncryptionAskedBattery('FileSystemBackend over VolatileFileSystem', () {
    final disk = VolatileFileSystem();
    return (
      backend: fileSystemBackendWithSeams('/store', os: disk),
      files: () async => [
        await for (final entry in disk.listFolder('/store', recursive: true))
          entry.path,
      ]..sort(),
    );
  });
  runEncryptionAskedUpgradeBattery();
  runDamagedUpgradeBattery();
  runNewerPartRecordBattery();
  runEtaglessJudgmentBattery();
  runStreamErrorPlaceBattery('PartStoreBackend over MemoryPartStore', () {
    final parts = ForwardingPartStore.memory(maxValueBytes: 1024 * 1024);
    return (
      store: partStoreBackend(store: parts, partSize: 64),
      holds: () async => [
        ...parts.recordKeys.where(
          (key) => !isReservedRecordName(key) && !isStateKey(key),
        ),
        ...await orphanGenerations(parts),
      ],
    );
  });
  runStreamErrorPlaceBattery('InMemoryBackend', () {
    final store = InMemoryBackend();
    return (
      store: store,
      holds: () async => [
        for (final entry in await store.walk('').toList())
          if (!isStateKey(entry.key)) entry.key,
      ],
    );
  });
  runHostileRecordBattery(
    'PartStoreBackend over MemoryPartStore',
    partStoreObjectRecord1_0,
    hostilePartStore,
  );
  for (final conditions in [true, false]) {
    runDamagedRecordBattery(
      'PartStoreBackend over MemoryPartStore, conditions $conditions',
      () => damageablePartStore(conditions: conditions),
    );
  }
  runMoveBucketBattery('InMemoryBackend', (_) => InMemoryBackend());
  runMoveBucketBattery(
    'PartStoreBackend over MemoryPartStore',
    (_) => partStoreBackend(),
  );
  runMovePrefixBattery('InMemoryBackend', (_) => InMemoryBackend());
  runBulkOverlapBattery('InMemoryBackend', (_) => InMemoryBackend());
  runBulkOverlapBattery(
    'a backend without a mover',
    (_) => withoutMover(InMemoryBackend()),
  );
  runBulkOverlapBattery(
    'PartStoreBackend over MemoryPartStore',
    (_) => partStoreBackend(),
  );
  runBulkOverlapBattery(
    'EncryptedBackend over InMemoryBackend',
    (bucket) => encryptedOver(InMemoryBackend(), bucket: bucket),
  );
  runMovePrefixBattery(
    'PartStoreBackend over MemoryPartStore',
    (_) => partStoreBackend(),
  );
  runConflictingPairBattery('InMemoryBackend (runner)', () {
    final memory = InMemoryBackend();
    return (
      stack: memory,
      plant: (String key, Uint8List bytes) async => memory.plant(key, bytes),
      readable: true,
    );
  });
}
