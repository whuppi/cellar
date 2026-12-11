/// Runs the IDENTICAL batteries as native_runner_test.dart, in a real
/// Chrome — plus the suites only a browser can host: conformance over
/// real IndexedDB, Blob-URL materialization, and volumes.
///
/// Run with `dart test -p chrome test/runners/web_runner_test.dart`
/// (never `flutter test --platform chrome` — see dart_test.yaml).
@TestOn('browser')
library;

import 'dart:typed_data';

import 'package:test/test.dart';

import '../batteries/capability_law_battery.dart';
import '../batteries/cellar_battery.dart';
import '../batteries/changes_battery.dart';
import '../batteries/chunk_records_battery.dart';
import '../batteries/chunked_atomic_battery.dart';
import '../batteries/chunked_battery.dart';
import '../batteries/chunked_commit_battery.dart';
import '../batteries/chunk_coordination_battery.dart';
import '../batteries/chunked_swap_battery.dart';
import '../batteries/conditions_battery.dart';
import '../batteries/conformance_battery.dart';
import '../batteries/core_battery.dart';
import '../batteries/encrypted_battery.dart';
import '../batteries/encrypted_one_commit_battery.dart';
import '../batteries/eviction_order_battery.dart';
import '../batteries/eviction_order_model_battery.dart';
import '../batteries/key_hash_battery.dart';
import '../batteries/key_namespace_battery.dart';
import '../batteries/key_queue_battery.dart';
import '../batteries/legacy_pair_battery.dart';
import '../batteries/lifecycle_battery.dart';
import '../batteries/move_bucket_battery.dart';
import '../batteries/move_time_battery.dart';
import '../batteries/persistence_battery.dart';
import '../batteries/scope_battery.dart';
import '../batteries/stack_battery.dart';
import '../batteries/state_record_battery.dart';
import '../batteries/state_scope_battery.dart';
import '../batteries/stored_bytes_battery.dart';
import '../batteries/stored_total_model_battery.dart';
import '../batteries/testing_library_battery.dart';
import '../batteries/two_writers_battery.dart';
import '../harness/atomic_backend.dart';
import '../harness/capability_wrapper.dart';
import '../harness/fake_encryptor.dart';
import '../batteries/checksum_battery.dart';
import '../batteries/checksum_cellar_battery.dart';
import '../batteries/same_key_battery.dart';
import '../harness/faulty_backend.dart';
import '../harness/in_memory_backend.dart';
import '../harness/planted_objects.dart';
import '../harness/checksum_stacks.dart';
import '../harness/same_key_stacks.dart';
import '../platform/web/indexed_db_blob_battery.dart';
import '../platform/web/indexed_db_commit_battery.dart';
import '../platform/web/indexed_db_conditions_battery.dart';
import '../platform/web/indexed_db_other_writers_battery.dart';
import '../platform/web/indexed_db_persistence_battery.dart';
import '../platform/web/indexed_db_two_instances_battery.dart';
import '../platform/web/support_probe_battery.dart';
import '../platform/web/volumes_battery.dart';

import 'package:cellar/cellar.dart' show Cellar;
import 'package:cellar/cellar_lowlevel.dart';

void main() {
  // ── The same contract runs, byte-identical to the VM ──
  runStorageBackendConformance('InMemoryBackend', create: InMemoryBackend.new);
  runStorageBackendConformance(
    'ChunkedBackend over InMemory',
    create: () =>
        ChunkedBackend(inner: InMemoryBackend(), chunkSize: 64 * 1024),
  );
  runStorageBackendConformance(
    'ChunkedBackend over a wrapper that hides a chunk store',
    create: () => ChunkedBackend(
      inner: CapabilityWrapper(AtomicBackend(InMemoryBackend())),
      chunkSize: 64 * 1024,
    ),
  );
  runStorageBackendConformance(
    'ChunkedBackend over a chunk store',
    create: () => ChunkedBackend(
      inner: AtomicBackend(InMemoryBackend()),
      chunkSize: 64 * 1024,
    ),
  );
  runStorageBackendConformance(
    'EncryptedBackend over InMemory',
    create: () => EncryptedBackend(
      inner: InMemoryBackend(),
      encryptor: FakeEncryptor(),
      keyResolver: const FixedKeyResolver('conformance-key'),
    ),
  );

  // ── What each stack declares, and what a scope does without it ──
  runCapabilityLaw(
    'InMemoryBackend',
    InMemoryBackend.new,
    offers: {'mover', 'storedBytes', 'conditions'},
  );
  runCapabilityLaw(
    'ChunkedBackend over InMemory',
    () => ChunkedBackend(inner: InMemoryBackend(), chunkSize: 64 * 1024),
    offers: {'storedBytes', 'conditions', 'verifier'},
  );
  runCapabilityLaw(
    'ChunkedBackend over a wrapper that hides a chunk store',
    () => ChunkedBackend(
      inner: CapabilityWrapper(AtomicBackend(InMemoryBackend())),
      chunkSize: 64 * 1024,
    ),
    offers: {'storedBytes', 'conditions', 'verifier'},
  );
  runCapabilityLaw(
    'ChunkedBackend over a chunk store',
    () => ChunkedBackend(
      inner: AtomicBackend(InMemoryBackend()),
      chunkSize: 64 * 1024,
    ),
    offers: {'mover', 'storedBytes', 'conditions', 'verifier'},
  );
  runCapabilityLaw(
    'EncryptedBackend over InMemory',
    () => EncryptedBackend(
      inner: InMemoryBackend(),
      encryptor: FakeEncryptor(),
      keyResolver: const FixedKeyResolver('conformance-key'),
    ),
    offers: {'mover', 'storedBytes', 'conditions'},
  );

  // ── The same feature batteries ──
  runCoreBattery();
  runKeyHashBattery();
  runKeyQueueBattery();
  runPureSameKeyBatteries();
  runChecksumCellarBattery();
  for (final stack in pureChecksumStacks) {
    runChecksumBattery(stack.label, stack.create, encrypts: stack.encrypts);
  }
  runPureStoredBytesBatteries();
  runPureStoredTotalModelBatteries(seeds: 5, slowSeeds: 1);
  runSameKeyChunkBattery('over InMemory', atomic: false);
  runSameKeyChunkBattery('over a chunk store', atomic: true);
  runScopeBattery();
  runChunkRecordsBattery();
  runChunkedBattery();
  runChunkedAtomicBattery();
  runChunkedCommitBattery();
  runChunkedSwapBattery();
  runChunkCoordinationBattery();
  runEncryptedBattery();
  runEncryptedOneCommitBattery(
    'InMemoryBackend',
    () => (store: InMemoryBackend(), close: () async {}),
  );
  runEncryptedOneCommitBattery(
    'ChunkedBackend over InMemory',
    () => (
      store: ChunkedBackend(inner: InMemoryBackend(), chunkSize: 1024),
      close: () async {},
    ),
  );
  runEncryptedOneCommitBattery(
    'ChunkedBackend over a chunk store',
    () => (
      store: ChunkedBackend(
        inner: AtomicBackend(InMemoryBackend()),
        chunkSize: 1024,
      ),
      close: () async {},
    ),
  );
  runCellarBattery();
  runChangesBattery();
  runLifecycleBattery();
  runEvictionOrderBattery();
  runEvictionOrderModelBattery(seeds: 100);
  runPureStateScopeBatteries();
  runStateEncryptionBattery();
  runStateTimerBattery();
  runStateRecordBattery('InMemoryBackend', () {
    final memory = InMemoryBackend();
    return () => memory;
  });
  runStateRecordBattery('ChunkedBackend over InMemory', () {
    final memory = InMemoryBackend();
    return () => ChunkedBackend(inner: memory, chunkSize: 64);
  });
  runStackBattery();
  runPersistenceBattery();

  // ── Browser-only: the substrate a VM cannot host ──
  var dbCounter = 0;
  runStorageBackendConformance(
    'IndexedDbBackend',
    create: () =>
        IndexedDbBackend(databaseName: 'cellar_conformance_${dbCounter++}'),
    supportsMaterialize: true,
  );
  runCapabilityLaw(
    'IndexedDbBackend',
    () =>
        IndexedDbBackend(databaseName: 'cellar_capability_law_${dbCounter++}'),
    offers: {
      'volumes',
      'mover',
      'storedBytes',
      'conditions',
      'verifier',
      'materializer',
      'persistence',
    },
  );
  late IndexedDbBackend lawIdb;
  runCapabilityLaw(
    'EncryptedBackend over IndexedDbBackend',
    () {
      lawIdb = IndexedDbBackend(
        databaseName: 'cellar_capability_law_${dbCounter++}',
      );
      return EncryptedBackend(
        inner: lawIdb,
        encryptor: FakeEncryptor(),
        keyResolver: const FixedKeyResolver('conformance-key'),
      );
    },
    closeInner: () => lawIdb.dispose(),
    offers: {
      'volumes',
      'mover',
      'storedBytes',
      'conditions',
      'verifier',
      'materializer',
      'persistence',
    },
  );
  InstrumentedSameKeyStack idbSameKeyStack({bool encrypted = false}) {
    final idb = IndexedDbBackend(
      databaseName: 'cellar_same_key_${dbCounter++}',
      chunkSize: sameKeyChunkSize,
    );
    final store = idb.inner.capabilities.chunkStore!;
    final faulty = FaultyBackend(idb);
    return (
      backend: encrypted
          ? EncryptedBackend(
              inner: faulty,
              encryptor: FakeEncryptor(
                streamChunkSize: sameKeyEncryptionChunkSize,
              ),
              keyResolver: const FixedKeyResolver('same-key'),
            )
          : idb,
      checkResidue: chunkResidueCheck(idb, () => store.listKeys('')),
      holdNextWriteStreamEnd: encrypted ? faulty.holdNextWriteStreamEnd : null,
      holdNextRangeRead: encrypted ? faulty.holdNextReadRange : null,
      holdNextDeletePrefix: null,
    );
  }

  // A chunk record is damaged through the raw store under the chunk layer. The
  // raw store lies below the layer's own reads, so no read of a body can be
  // held there.
  ChecksumStack idbChecksumStack({bool encrypted = false}) {
    final name = 'cellar_checksum_${dbCounter++}';
    IndexedDbBackend open({
      required bool checksum,
      required bool verifyReads,
    }) => IndexedDbBackend(
      databaseName: name,
      chunkSize: checksumChunkSize,
      checksum: checksum,
      verifyReads: verifyReads,
    );
    final records = open(checksum: false, verifyReads: false);
    return (
      open: ({required checksum, required verifyReads}) {
        final idb = open(checksum: checksum, verifyReads: verifyReads);
        return encrypted ? encryptedForChecksum(idb) : idb;
      },
      corrupt: (key) => flipChunkRecord(records.inner, key),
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
      corrupt: (String bucket, String key) async {
        final raw = IndexedDbBackend(databaseName: '${name}__$bucket');
        try {
          await flipChunkRecord(raw.inner, key);
        } finally {
          await raw.dispose();
        }
      },
    );
  });
  runStoredBytesBattery('IndexedDbBackend', () {
    final idb = IndexedDbBackend(
      databaseName: 'cellar_stored_bytes_${dbCounter++}',
      chunkSize: sameKeyChunkSize,
    );
    return plainStack(idb, close: idb.dispose);
  });
  runStoredBytesBattery('EncryptedBackend over IndexedDbBackend', () {
    final idb = IndexedDbBackend(
      databaseName: 'cellar_stored_bytes_${dbCounter++}',
      chunkSize: sameKeyChunkSize,
    );
    return plainStack(
      EncryptedBackend(
        inner: idb,
        encryptor: FakeEncryptor(streamChunkSize: sameKeyEncryptionChunkSize),
        keyResolver: const FixedKeyResolver('stored-bytes'),
      ),
      materializes: true,
      close: idb.dispose,
    );
  });
  runStoredTotalModelBattery('IndexedDbBackend', () {
    final idb = IndexedDbBackend(
      databaseName: 'cellar_stored_total_${dbCounter++}',
      chunkSize: sameKeyChunkSize,
    );
    return plainStack(idb, close: idb.dispose);
  }, seeds: 5);
  runStoredTotalModelBattery('EncryptedBackend over IndexedDbBackend', () {
    final idb = IndexedDbBackend(
      databaseName: 'cellar_stored_total_${dbCounter++}',
      chunkSize: sameKeyChunkSize,
    );
    return plainStack(
      EncryptedBackend(
        inner: idb,
        encryptor: FakeEncryptor(streamChunkSize: sameKeyEncryptionChunkSize),
        keyResolver: const FixedKeyResolver('stored-total'),
      ),
      close: idb.dispose,
    );
  }, seeds: 5);
  runSameKeyBattery(
    'IndexedDbBackend',
    idbSameKeyStack,
    serialisesStreams: false,
  );
  runSameKeyBattery(
    'EncryptedBackend over IndexedDbBackend',
    () => idbSameKeyStack(encrypted: true),
    serialisesStreams: true,
    holdsStreamEnd: true,
    holdsRangeRead: true,
    encrypts: true,
  );
  runEncryptedOneCommitBattery('IndexedDbBackend', () {
    final idb = IndexedDbBackend(
      databaseName: 'cellar_one_commit_${dbCounter++}',
    );
    return (store: idb, close: idb.dispose);
  });
  runKeyNamespaceBattery(
    'IndexedDbBackend',
    () => IndexedDbBackend(databaseName: 'cellar_namespace_${dbCounter++}'),
  );
  MoveTimeStack idbMoveTimeStack(
    StorageBackend Function(IndexedDbBackend idb) wrap,
  ) {
    final idb = IndexedDbBackend(
      databaseName: 'cellar_move_time_${dbCounter++}',
    );
    final store = idb.inner.capabilities.chunkStore!;
    return (
      stack: wrap(idb),
      // The raw store, written to straight: the record that holds an
      // object's manifest, stamped with an older time.
      restamp: (String key, DateTime when) async {
        final record = '$key${ChunkedBackend.manifestSuffix}';
        final info = (await idb.inner.head(record))!;
        await store.applyAtomically(
          puts: {
            record: (
              bytes: Uint8List(0),
              options: WriteOptions(
                contentType: info.contentType,
                metadata: info.metadata,
              ),
            ),
          },
          deletes: const [],
          writtenAt: {record: when},
        );
      },
      records: () => store.listKeys(''),
    );
  }

  runMoveTimeBattery('IndexedDbBackend', () => idbMoveTimeStack((idb) => idb));
  runMoveTimeBattery(
    'EncryptedBackend over IndexedDbBackend',
    () => idbMoveTimeStack(
      (idb) => EncryptedBackend(
        inner: idb,
        encryptor: FakeEncryptor(),
        keyResolver: const FixedKeyResolver('move-time-key'),
      ),
    ),
  );
  runConditionsBattery(
    'InMemoryBackend',
    () => (stack: InMemoryBackend(), files: null, dispose: null),
    conditions: true,
  );
  runConditionsBattery(
    'InMemoryBackend without conditions',
    () =>
        (stack: InMemoryBackend(conditions: false), files: null, dispose: null),
    conditions: false,
  );
  runConditionsBattery(
    'ChunkedBackend over InMemory',
    () => (
      stack: ChunkedBackend(inner: InMemoryBackend()),
      files: null,
      dispose: null,
    ),
    conditions: true,
  );
  runConditionsBattery(
    'ChunkedBackend over InMemory without conditions',
    () => (
      stack: ChunkedBackend(inner: InMemoryBackend(conditions: false)),
      files: null,
      dispose: null,
    ),
    conditions: false,
  );
  runConditionsBattery(
    'ChunkedBackend over a chunk store',
    () => (
      stack: ChunkedBackend(inner: AtomicBackend(InMemoryBackend())),
      files: null,
      dispose: null,
    ),
    conditions: true,
  );
  runConditionsBattery(
    'EncryptedBackend over InMemory',
    () => (
      stack: EncryptedBackend(
        inner: InMemoryBackend(),
        encryptor: FakeEncryptor(),
        keyResolver: const FixedKeyResolver('conditions-key'),
      ),
      files: null,
      dispose: null,
    ),
    conditions: true,
  );
  runConditionsBattery(
    'EncryptedBackend over InMemory without conditions',
    () => (
      stack: EncryptedBackend(
        inner: InMemoryBackend(conditions: false),
        encryptor: FakeEncryptor(),
        keyResolver: const FixedKeyResolver('conditions-key'),
      ),
      files: null,
      dispose: null,
    ),
    conditions: false,
  );
  runConditionsBattery(
    'EncryptedBackend over ChunkedBackend over a chunk store',
    () => (
      stack: EncryptedBackend(
        inner: ChunkedBackend(inner: AtomicBackend(InMemoryBackend())),
        encryptor: FakeEncryptor(),
        keyResolver: const FixedKeyResolver('conditions-key'),
      ),
      files: null,
      dispose: null,
    ),
    conditions: true,
  );
  runConditionsBattery('IndexedDbBackend', () {
    final idb = IndexedDbBackend(
      databaseName: 'cellar_conditions_${dbCounter++}',
    );
    return (stack: idb, files: null, dispose: idb.dispose);
  }, conditions: true);
  runConditionsBattery('EncryptedBackend over IndexedDbBackend', () {
    final idb = IndexedDbBackend(
      databaseName: 'cellar_conditions_${dbCounter++}',
    );
    return (
      stack: EncryptedBackend(
        inner: idb,
        encryptor: FakeEncryptor(),
        keyResolver: const FixedKeyResolver('conditions-key'),
      ),
      files: null,
      dispose: idb.dispose,
    );
  }, conditions: true);
  runMoveBucketBattery(
    'IndexedDbBackend',
    () => IndexedDbBackend(databaseName: 'cellar_move_bucket_${dbCounter++}'),
  );
  runLegacyPairBattery('IndexedDbBackend', () {
    final backend = IndexedDbBackend(
      databaseName: 'cellar_legacy_${dbCounter++}',
    );
    return (
      stack: backend,
      plant: (String key, Uint8List bytes) =>
          plantChunkedObject(backend.inner, key, bytes),
      readable: true,
    );
  });
  runStateScopeBattery(
    'IndexedDbBackend',
    () => IndexedDbBackend(databaseName: 'cellar_state_scope_${dbCounter++}'),
  );
  runStateRecordBattery('IndexedDbBackend', () {
    final name = 'cellar_state_record_${dbCounter++}';
    return () => IndexedDbBackend(databaseName: name);
  });
  runTestingLibraryBattery();
  runIndexedDbBlobBattery();
  runIndexedDbCommitBattery();
  runIndexedDbConditionsBattery();
  runIndexedDbTwoInstancesBattery();
  runIndexedDbOtherWritersBattery();
  runIndexedDbPersistenceBattery();
  runSupportProbeBattery();
  runTwoWritersBattery('IndexedDbBackend', () {
    final name = 'cellar_two_writers_${dbCounter++}';
    final a = IndexedDbBackend(databaseName: name, chunkSize: sameKeyChunkSize);
    final b = IndexedDbBackend(databaseName: name, chunkSize: sameKeyChunkSize);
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
}
