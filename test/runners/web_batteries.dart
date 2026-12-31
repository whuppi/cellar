/// The batteries of the web suite: every one the browser runs. Each web
/// runner sets up its browser, then calls [runWebBatteries]: the list is
/// written here once, so no runner copies it.
library;

import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart' show BucketConfig, Cellar, CellarEncryption;
import 'package:cellar/src/format/specs/indexed_db/format_2_0.dart'
    show indexedDbObjectsRow2_0;
import 'package:cellar/src/format/specs/part_store/format_1_0.dart'
    show partStoreObjectRecord1_0;
import 'package:cellar/src/decorators/encrypted/encrypted_backend.dart'
    show encryptedBackendQueued;
import 'package:cellar/src/rules/key_validation.dart'
    show isReservedRecordName, isStateKey;
import 'package:test/test.dart' show addTearDown;

import '../../tool/compat/web/idb_io.dart' show deleteDatabases;
import '../batteries/age_stamp_battery.dart';
import '../batteries/ask_law_battery.dart';
import '../batteries/asks_battery.dart';
import '../batteries/blocking_battery.dart';
import '../batteries/broken_fakes_battery.dart';
import '../batteries/crc32_forms_battery.dart';
import '../batteries/in_turns_battery.dart';
import '../batteries/pause_battery.dart';
import '../batteries/longest_block_battery.dart';
import '../batteries/capability_law_battery.dart';
import '../batteries/cellar_battery.dart';
import '../batteries/cellar_dispose_open_battery.dart';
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
import '../batteries/own_records_battery.dart';
import '../batteries/part_store_battery.dart';
import '../batteries/part_store_faults_battery.dart';
import '../batteries/part_store_moves_battery.dart';
import '../batteries/part_store_ranges_battery.dart';
import '../batteries/part_store_seal_battery.dart';
import '../batteries/rev_law_battery.dart';
import '../format/binary_layout_battery.dart';
import '../format/door_battery.dart';
import '../format/file_system_names_battery.dart';
import '../format/name_check_battery.dart';
import '../format/part_store_spec_battery.dart';
import '../format/record_build_battery.dart';
import '../format/store_validator_battery.dart';
import '../platform/web/chunk_buffer_web_battery.dart';
import '../platform/web/later_minor_indexed_db_battery.dart';
import '../platform/web/indexed_db_mark_writer_battery.dart';
import '../platform/web/indexed_db_mark_born_battery.dart';
import '../platform/web/indexed_db_repointed_blobs_battery.dart';
import '../platform/web/indexed_db_row_clear_tombstone_battery.dart';
import '../platform/web/indexed_db_row_copy_battery.dart';
import '../platform/web/indexed_db_row_etag_battery.dart';
import '../platform/web/indexed_db_row_kept_battery.dart';
import '../platform/web/indexed_db_row_locks_battery.dart';
import '../platform/web/indexed_db_damaged_old_battery.dart';
import '../platform/web/indexed_db_row_parts_battery.dart';
import '../platform/web/indexed_db_row_volume_battery.dart';
import '../platform/web/indexed_db_row_unknown_battery.dart';
import '../batteries/persistence_battery.dart';
import '../batteries/rethrow_battery.dart';
import '../batteries/same_key_battery.dart';
import '../batteries/scope_battery.dart';
import '../batteries/stack_battery.dart';
import '../batteries/state_record_battery.dart';
import '../batteries/state_scope_battery.dart';
import '../batteries/store_access_battery.dart';
import '../batteries/stored_bytes_battery.dart';
import '../batteries/stored_total_model_battery.dart';
import '../batteries/stream_ownership_battery.dart';
import '../batteries/testing_library_battery.dart';
import '../batteries/callbacks_battery.dart';
import '../batteries/cellar_names_stamp_battery.dart';
import '../batteries/chunk_drain_blocking_battery.dart';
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
import '../harness/damageable_store.dart';
import '../harness/checksum_stacks.dart';
import '../harness/faulty_backend.dart';
import '../harness/in_memory_backend.dart';
import '../harness/key_length_stacks.dart';
import '../harness/part_stacks.dart';
import '../harness/same_key_stacks.dart';
import '../platform/web/ask_law_battery.dart';
import '../platform/web/chunk_two_instance_indexed_db.dart';
import '../platform/web/compat_driver_web.dart';
import '../platform/web/compat_fixtures_web_battery.dart';
import '../platform/web/idb_dump_battery.dart';
import '../platform/web/indexed_db_blob_battery.dart';
import '../platform/web/indexed_db_commit_battery.dart';
import '../platform/web/indexed_db_conditions_battery.dart';
import '../platform/web/indexed_db_dispose_work_battery.dart';
import '../platform/web/indexed_db_helpers.dart';
import '../platform/web/indexed_db_key_locks_battery.dart';
import '../platform/web/indexed_db_metadata_rewrite_battery.dart';
import '../platform/web/indexed_db_migrations_battery.dart';
import '../platform/web/indexed_db_old_move_battery.dart';
import '../platform/web/indexed_db_old_page_battery.dart';
import '../platform/web/indexed_db_old_tab_battery.dart';
import '../platform/web/indexed_db_other_writers_battery.dart';
import '../platform/web/indexed_db_commit_proof_battery.dart';
import '../platform/web/indexed_db_no_value_battery.dart';
import '../platform/web/indexed_db_persistence_battery.dart';
import '../platform/web/indexed_db_plaintext_handles_battery.dart';
import '../platform/web/indexed_db_repair_battery.dart';
import '../platform/web/indexed_db_reserved_space_battery.dart';
import '../platform/web/indexed_db_spec_battery.dart';
import '../platform/web/indexed_db_storage_battery.dart';
import '../platform/web/indexed_db_stranger_battery.dart';
import '../platform/web/indexed_db_transferred_battery.dart';
import '../platform/web/indexed_db_two_instances_battery.dart';
import '../platform/web/indexed_db_volume_key_path_battery.dart';
import '../platform/web/readme_web_samples_battery.dart';
import '../platform/web/sealed_format_web.dart';
import '../platform/web/support_probe_battery.dart';
import '../platform/web/volumes_battery.dart';
import '../harness/forwarding_part_store.dart';
import '../harness/test_encryption.dart';
import '../harness/test_scoped_store.dart';

void runWebBatteries() {
  runPureKeyLengthBatteries();
  registerPackTests();
  registerIdbDumpCodecTests();
  registerIdbDumpTests();
  registerCompatWebFixturesBattery();
  registerSealedFormatWebTests();
  registerCompatSharedTests(
    selection: compatSeedsFromHybrid,
    replay: compatWebReplay,
  );
  // ── The same contract runs, byte-identical to the VM ──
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
    'IndexedDbBackend',
    () => endsWithTest(
      IndexedDbBackend(
        databaseName: 'cellar_rev_${DateTime.now().microsecondsSinceEpoch}',
      ),
    ),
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

  // ── The same feature batteries ──
  runFakeTimeCanary();
  runFakeTimeBattery();
  runCoreBattery();
  runChunkBufferBattery();
  registerChunkBufferWebBattery();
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
  runPureStoredTotalModelBatteries(seeds: 5, slowSeeds: 1);
  runPartStoreBattery();
  registerPartStoreSpecTests();
  registerPartStoreMovesBattery();
  registerPartStoreFaultsBattery();
  registerPartStoreRangesBattery();
  registerPartStoreSealBattery();
  registerLaterMinorEncryptionTests();
  registerLaterMinorPartStoreTests();
  registerLaterMinorCellarStateTests();
  registerLaterMinorIndexedDbTests();
  registerIndexedDbMarkWriterTests();
  registerIndexedDbMarkBornTests();
  registerIndexedDbRowUnknownTests();
  registerIndexedDbRowPartsTests();
  registerIndexedDbDamagedOldTests();
  registerIndexedDbRowLocksTests();
  registerIndexedDbRowVolumeTests();
  registerIndexedDbRowKeptTests();
  registerIndexedDbRowClearTombstoneTests();
  registerIndexedDbRowCopyTests();
  registerIndexedDbRowEtagTests();
  registerRecordBuildTests();
  registerNameCheckTests();
  registerFileSystemNamesTests();
  registerDoorTests();
  registerBinaryLayoutTests();
  registerStoreValidatorTests();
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
  registerIndexedDbTransferredTests();
  registerIndexedDbDisposeWorkTests();
  runHeaderReadBattery('InMemoryBackend', InMemoryBackend.new);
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
  runWalkBattery(
    'PartStoreBackend over MemoryPartStore',
    (_) => partStoreBackend(partSize: 64),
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

  // ── Browser-only: the substrate a VM cannot host ──
  var dbCounter = 0;
  Future<BlockingStore> blockingStore() async {
    final name = 'cellar_blocking_${dbCounter++}';
    return ({CellarEncryption? encryption}) {
      final cellar = Cellar(
        name: name,
        buckets: const {'default': blockingBucket},
        encryption: encryption,
      );
      addTearDown(cellar.dispose);
      return cellar;
    };
  }

  // Chrome holds a page for 5 ms and more several times a second while a database
  // works, with no cellar in it, so a listing here is a short one. The part store
  // holds the long one to the law: it has the same loops, and no such gaps.
  runBlockingBattery('IndexedDbBackend', blockingStore, listed: (64, 512));
  runPauseBattery('IndexedDbBackend', blockingStore);
  runStreamOwnershipBattery('IndexedDbBackend', blockingStore);
  runAsksBattery(
    'IndexedDbBackend',
    blockingStore,
    // The copy and the sum of each of the 4 parts of 4 MiB: 4 x 63.
    write: (0, 252),
    // The sum of each part, 4 x 63, and the join of the parts, 4 x (63 + 1).
    read: (0, 508),
  );
  runLargeChunkDrainBattery(
    'IndexedDbBackend',
    () async => endsWithTest(
      IndexedDbBackend(databaseName: 'cellar_drain_blocking_${dbCounter++}'),
    ),
    platformStep: blobOfOnePart,
  );
  runMoveRewritingBattery(
    'IndexedDbBackend',
    () => endsWithTest(
      IndexedDbBackend(databaseName: 'cellar_move_rewriting_${dbCounter++}'),
    ),
  );
  runCellarNamesStampBattery(
    'IndexedDbBackend',
    () => endsWithTest(
      IndexedDbBackend(databaseName: 'cellar_names_stamp_${dbCounter++}'),
    ),
  );
  runHeaderReadBattery(
    'IndexedDbBackend',
    () => endsWithTest(
      IndexedDbBackend(databaseName: 'cellar_header_reads_${dbCounter++}'),
    ),
  );
  for (final encrypted in [false, true]) {
    final layer = encrypted ? 'EncryptedBackend over ' : '';
    runOwnRecordsBattery(
      '${layer}PartStoreBackend',
      partStoreBackend,
      encrypted: encrypted,
    );
    runOwnRecordsBattery(
      '${layer}IndexedDbBackend',
      () => endsWithTest(
        IndexedDbBackend(databaseName: 'cellar_own_records_${dbCounter++}'),
      ),
      encrypted: encrypted,
    );
  }
  runKeyLengthBattery(
    'IndexedDbBackend',
    (_) async => keyLengthStackOf(
      endsWithTest(
        IndexedDbBackend(databaseName: 'cellar_key_length_${dbCounter++}'),
      ),
    ),
  );
  runKeyLengthBattery(
    'EncryptedBackend over IndexedDbBackend',
    (bucket) async => keyLengthStackOf(
      encryptedOver(
        endsWithTest(
          IndexedDbBackend(databaseName: 'cellar_key_length_${dbCounter++}'),
        ),
        bucket: bucket,
      ),
    ),
  );
  runOwnKeyBattery('InMemoryBackend', InMemoryBackend.new);
  runOwnKeyBattery(
    'PartStoreBackend over MemoryPartStore',
    () => partStoreBackend(partSize: 64),
  );
  runOwnKeyBattery(
    'IndexedDbBackend',
    () => endsWithTest(
      IndexedDbBackend(databaseName: 'cellar_own_key_${dbCounter++}'),
    ),
    volumes: true,
  );
  runWalkBattery(
    'IndexedDbBackend',
    (_) => endsWithTest(
      IndexedDbBackend(databaseName: 'cellar_walk_${dbCounter++}'),
    ),
  );
  runWalkBattery(
    'EncryptedBackend over IndexedDbBackend',
    (bucket) => encryptedOver(
      endsWithTest(
        IndexedDbBackend(databaseName: 'cellar_walk_${dbCounter++}'),
      ),
      bucket: bucket,
    ),
  );
  runStorageBackendConformance(
    'IndexedDbBackend',
    create: (_) => damageableBackend(
      damageableIndexedDb('cellar_conformance_${dbCounter++}'),
    ),
    supportsMaterialize: true,
  );
  runCapabilityLaw(
    'IndexedDbBackend',
    () => endsWithTest(
      IndexedDbBackend(databaseName: 'cellar_capability_law_${dbCounter++}'),
    ),
    offers: {
      'volumes',
      'mover',
      'storedBytes',
      'conditions',
      'verifier',
      'materializer',
      'persistence',
      'ageStamps',
      'clearer',
    },
  );
  late IndexedDbBackend lawIdb;
  runCapabilityLaw(
    'EncryptedBackend over IndexedDbBackend',
    () {
      lawIdb = endsWithTest(
        IndexedDbBackend(databaseName: 'cellar_capability_law_${dbCounter++}'),
      );
      return encryptedOver(lawIdb);
    },
    closeInner: () => lawIdb.dispose(),
    offers: {
      'volumes',
      'mover',
      'storedBytes',
      'conditions',
      'encryption',
      'verifier',
      'materializer',
      'persistence',
      'ageStamps',
      'clearer',
    },
  );
  runJumpBattery(
    'IndexedDbBackend',
    () => endsWithTest(
      IndexedDbBackend(databaseName: 'cellar_jump_${dbCounter++}'),
    ),
  );
  InstrumentedSameKeyStack idbSameKeyStack({bool encrypted = false}) {
    final name = 'cellar_same_key_${dbCounter++}';
    final idb = IndexedDbBackend(databaseName: name);
    final faulty = FaultyBackend(idb);
    final encryptedBackend = encrypted ? encryptedOver(faulty) : null;
    return (
      backend: encryptedBackend ?? idb,
      checkResidue: () async {
        await idb.capabilities.leftovers!.sweep();
        await expectIndexedDbNoResidue(name);
        await idb.dispose();
      },
      holdNextWriteStreamEnd: encrypted ? faulty.holdNextWriteStreamEnd : null,
      holdNextRangeRead: encrypted ? faulty.holdNextReadRange : null,
      holdNextDeletePrefix: null,
      queued: encryptedBackend == null
          ? null
          : (key, count) =>
                encryptedBackendQueued(encryptedBackend, key, count),
    );
  }

  // A part row is damaged straight in the browser's `parts` store, below the
  // backend's own reads, so no read of a body can be held there.
  ChecksumStack idbChecksumStack({bool encrypted = false}) {
    final name = 'cellar_checksum_${dbCounter++}';
    IndexedDbBackend open({
      required bool checksum,
      required bool verifyReads,
    }) => endsWithTest(
      IndexedDbBackend(
        databaseName: name,
        checksum: checksum,
        verifyReads: verifyReads,
      ),
    );
    return (
      open: ({required checksum, required verifyReads}) {
        final idb = open(checksum: checksum, verifyReads: verifyReads);
        return encrypted ? encryptedOver(idb) : idb;
      },
      corrupt: (key) => flipStoredBodyByte(name, key),
      holdNextBodyRead: null,
    );
  }

  runChecksumBattery(
    'IndexedDbBackend',
    idbChecksumStack,
    holdsBodyReads: false,
  );
  runChecksumBattery(
    'EncryptedBackend over IndexedDbBackend',
    () => idbChecksumStack(encrypted: true),
    encrypts: true,
    holdsBodyReads: false,
  );
  runChecksumCellarEndToEnd('IndexedDB', (buckets) async {
    final name = 'cellar_checksum_e2e_${dbCounter++}';
    final cellar = Cellar(name: name, buckets: buckets);
    return (
      cellar: cellar,
      corrupt: (String bucket, String key) =>
          flipStoredBodyByte('${name}__$bucket', key),
      dispose: cellar.dispose,
    );
  });
  runStoredBytesBattery('IndexedDbBackend', () {
    final idb = endsWithTest(
      IndexedDbBackend(databaseName: 'cellar_stored_bytes_${dbCounter++}'),
    );
    return plainStack(idb, close: idb.dispose);
  });
  runStoredBytesBattery('EncryptedBackend over IndexedDbBackend', () {
    final idb = endsWithTest(
      IndexedDbBackend(databaseName: 'cellar_stored_bytes_${dbCounter++}'),
    );
    return plainStack(
      encryptedOver(idb),
      materializes: true,
      close: idb.dispose,
    );
  });
  runStoredTotalModelBattery('IndexedDbBackend', () {
    final idb = endsWithTest(
      IndexedDbBackend(databaseName: 'cellar_stored_total_${dbCounter++}'),
    );
    return plainStack(idb, close: idb.dispose);
  }, seeds: 5);
  runStoredTotalModelBattery('EncryptedBackend over IndexedDbBackend', () {
    final idb = endsWithTest(
      IndexedDbBackend(databaseName: 'cellar_stored_total_${dbCounter++}'),
    );
    return plainStack(encryptedOver(idb), close: idb.dispose);
  }, seeds: 5);
  runSameKeyBattery(
    'IndexedDbBackend',
    idbSameKeyStack,
    serializesStreams: false,
  );
  runSameKeyBattery(
    'EncryptedBackend over IndexedDbBackend',
    () => idbSameKeyStack(encrypted: true),
    serializesStreams: false,
    holdsStreamEnd: false,
    holdsRangeRead: true,
    encrypts: true,
  );
  SealedStore sealedIndexedDb() {
    final idb = endsWithTest(
      IndexedDbBackend(databaseName: 'cellar_sealed_${dbCounter++}'),
    );
    return (store: idb, close: idb.dispose);
  }

  runSealedObjectsBattery('IndexedDbBackend', sealedIndexedDb);
  runSealedLayerBattery('IndexedDbBackend', sealedIndexedDb);
  runSealedTransfersBattery('IndexedDbBackend', sealedIndexedDb);
  runEncryptedOneCommitBattery('IndexedDbBackend', () {
    final idb = endsWithTest(
      IndexedDbBackend(databaseName: 'cellar_one_commit_${dbCounter++}'),
    );
    return (store: idb, close: idb.dispose);
  });
  runKeyNamespaceBattery(
    'IndexedDbBackend',
    (_) => endsWithTest(
      IndexedDbBackend(databaseName: 'cellar_namespace_${dbCounter++}'),
    ),
  );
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
  runConditionsBattery('IndexedDbBackend', (_) {
    final idb = endsWithTest(
      IndexedDbBackend(databaseName: 'cellar_conditions_${dbCounter++}'),
    );
    return ConditionsStack(backend: idb, files: null, dispose: idb.dispose);
  }, conditions: true);
  runConditionsBattery('EncryptedBackend over IndexedDbBackend', (bucket) {
    final idb = endsWithTest(
      IndexedDbBackend(databaseName: 'cellar_conditions_${dbCounter++}'),
    );
    return ConditionsStack(
      backend: encryptedOver(idb, bucket: bucket),
      files: null,
      dispose: idb.dispose,
    );
  }, conditions: true);
  runEncryptionAskedBattery(
    'InMemoryBackend',
    () => (backend: InMemoryBackend(), files: null),
  );
  runEncryptionAskedBattery(
    'PartStoreBackend over MemoryPartStore',
    () => (backend: partStoreBackend(), files: null),
  );
  runEncryptionAskedBattery(
    'IndexedDbBackend',
    () => (
      backend: endsWithTest(
        IndexedDbBackend(
          databaseName: 'cellar_encryption_asked_${dbCounter++}',
        ),
      ),
      files: null,
    ),
  );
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
  runStreamErrorPlaceBattery('IndexedDbBackend', () {
    final name = 'cellar_stream_error_${dbCounter++}';
    final store = endsWithTest(IndexedDbBackend(databaseName: name));
    return (
      store: store,
      holds: () async {
        // The backend makes the database, never a look at its rows.
        await store.exists('any');
        final rows = await rawStringKeys(name, 'objects');
        final parts = await rawPartRows(name);
        final named = {
          for (final key in rows)
            (await rawObjectRecord(name, key))?['generation'],
        };
        return [
          ...rows.where((key) => !isStateKey(key)),
          for (final [_, generation, _] in parts)
            if (!named.contains(generation)) 'parts $generation',
        ];
      },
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
  runDamagedRecordBattery('IndexedDbBackend', () {
    final name = 'cellar_damaged_${dbCounter++}';
    return damageableIndexedDb(name);
  });
  runHostileRecordBattery(
    'IndexedDbBackend',
    indexedDbObjectsRow2_0,
    () => hostileIndexedDb('cellar_hostile_${dbCounter++}'),
  );
  runMoveBucketBattery(
    'IndexedDbBackend',
    (_) => endsWithTest(
      IndexedDbBackend(databaseName: 'cellar_move_bucket_${dbCounter++}'),
    ),
  );
  runMovePrefixBattery(
    'IndexedDbBackend',
    (_) => IndexedDbBackend(databaseName: 'cellar_move_prefix_${dbCounter++}'),
  );
  runBulkOverlapBattery(
    'IndexedDbBackend',
    (_) => endsWithTest(
      IndexedDbBackend(databaseName: 'cellar_overlap_${dbCounter++}'),
    ),
  );
  runBulkOverlapBattery(
    'EncryptedBackend over IndexedDbBackend',
    (bucket) => encryptedOver(
      endsWithTest(
        IndexedDbBackend(databaseName: 'cellar_overlap_${dbCounter++}'),
      ),
      bucket: bucket,
    ),
  );
  runConflictingPairBattery('IndexedDbBackend', () {
    final name = 'cellar_conflicting_pair_${dbCounter++}';
    final backend = endsWithTest(IndexedDbBackend(databaseName: name));
    var schemaMade = false;
    return (
      stack: backend,
      plant: (String key, Uint8List bytes) async {
        if (!schemaMade) {
          await makeOldStore(name);
          schemaMade = true;
        }
        await plantPlainOldRecord(name, key, bytes);
      },
      readable: true,
    );
  });
  runStateScopeBattery(
    'IndexedDbBackend',
    () => endsWithTest(
      IndexedDbBackend(databaseName: 'cellar_state_scope_${dbCounter++}'),
    ),
  );
  runStateRecordBattery('IndexedDbBackend', () {
    final name = 'cellar_state_record_${dbCounter++}';
    return () => endsWithTest(IndexedDbBackend(databaseName: name));
  });
  runTestingLibraryBattery();
  runCallbacksBattery();
  runGateRefusalBattery();
  runSharedPiecesBattery();
  runBrokenFakesBattery();
  runListPageKeysBattery();
  runIndexedDbAskLawBattery();
  runIndexedDbBlobBattery();
  runIndexedDbPlaintextHandlesBattery();
  runIndexedDbCommitBattery();
  runIndexedDbCommitProofBattery();
  runIndexedDbNoValueBattery();
  runIndexedDbVolumeKeyPathBattery();
  runIndexedDbConditionsBattery();
  runIndexedDbMetadataRewriteBattery();
  runIndexedDbTwoInstancesBattery();
  runIndexedDbRepointedBlobsBattery();
  runIndexedDbOtherWritersBattery();
  runIndexedDbStorageBattery();
  runIndexedDbMigrationsBattery();
  runIndexedDbOldMoveBattery();
  runIndexedDbPersistenceBattery();
  runIndexedDbReservedSpaceBattery();
  registerIndexedDbSpecTests();
  registerIndexedDbKeyLocksTests();
  runIndexedDbOldTabBattery();
  registerOldPageTests();
  runIndexedDbRepairBattery();
  registerChunkIndexedDbTwoInstanceTests();
  runIndexedDbStrangerBattery();
  runSupportProbeBattery();
  runTwoWritersBattery('IndexedDbBackend', () {
    final name = 'cellar_two_writers_${dbCounter++}';
    final a = endsWithTest(IndexedDbBackend(databaseName: name));
    final b = endsWithTest(IndexedDbBackend(databaseName: name));
    return (
      a: a,
      b: b,
      close: () async {
        await a.dispose();
        await b.dispose();
      },
    );
  }, seeds: 4);
  runVolumesBattery();
  runReadmeEncryptionClaimsBattery('Cellar over IndexedDB', () async {
    final app = 'cellar_readme_claims_${dbCounter++}';
    return (
      open:
          (
            Map<String, BucketConfig> buckets,
            CellarEncryption? encryption,
          ) async {
            final cellar = Cellar(
              name: app,
              buckets: buckets,
              defaultBucket: 'main',
              encryption: encryption,
            );
            await cellar.open();
            return cellar;
          },
      loseRecord: null,
    );
  });
  runReadmeWebSamplesBattery();
  // The samples name their cellar themselves, so each test deletes its
  // databases.
  runReadmeOwnCellarBattery('IndexedDB', () async {
    addTearDown(
      () => deleteDatabases([
        for (final bucket in [
          'default',
          'library',
          'image_cache',
          'downloads',
          'downloading',
        ])
          'jellyflix__$bucket',
      ]),
    );
    return StorageRoots(persistent: '/unused', purgeable: '/unused');
  });
}
