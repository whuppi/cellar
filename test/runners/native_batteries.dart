/// The batteries every native VM runner registers: the platform-blind
/// contract, feature and store batteries that run on the VM and on a
/// phone. The VM runner in native_runner_test.dart and the app in
/// test_app/integration_test/ both call registerNativeBatteries, so the
/// list lives here once.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:cellar/src/backends/file_system/file_system_backend_native.dart';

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
import '../batteries/checksum_battery.dart';
import '../batteries/checksum_cellar_battery.dart';
import '../batteries/same_key_battery.dart';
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
import '../harness/in_memory_backend.dart';
import '../harness/checksum_stacks.dart';
import '../harness/same_key_stacks.dart';
import '../harness/volatile_file_system.dart';

import 'package:cellar/cellar_lowlevel.dart' hide FileSystemBackend;

/// A stack over a [FileSystemBackend] on a temp folder that its `close`
/// removes after it has disposed the stack.
ConditionsStack _onDisk(StorageBackend Function(FileSystemBackend) wrap) {
  final folder = Directory.systemTemp.createTempSync('cellar_conditions_');
  final stack = wrap(FileSystemBackend(folder.path));
  return (
    stack: stack,
    files: null,
    dispose: () async {
      await stack.dispose();
      await folder.delete(recursive: true);
    },
  );
}

void registerNativeBatteries() {
  // ── The contract, over every pure backend ──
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

  // ── The feature batteries ──
  runTestingLibraryBattery();
  runCoreBattery();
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
    final a = FileSystemBackend('/store', os: disk);
    final b = FileSystemBackend('/store', os: disk);
    return (
      a: a,
      b: b,
      close: () async {
        await a.dispose();
        await b.dispose();
      },
    );
  }, seeds: 10);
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
  runKeyNamespaceBattery('InMemoryBackend', InMemoryBackend.new);
  runMoveTimeBattery('ChunkedBackend over a chunk store', () {
    final memory = InMemoryBackend();
    return (
      stack: ChunkedBackend(inner: AtomicBackend(memory)),
      restamp: (String key, DateTime when) async =>
          memory.setLastModified('$key${ChunkedBackend.manifestSuffix}', when),
      records: () async => [for (final info in await memory.list('')) info.key],
    );
  });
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
  runConditionsBattery(
    'ChunkedBackend over FileSystemBackend',
    () => _onDisk((backend) => ChunkedBackend(inner: backend)),
    conditions: true,
  );
  runConditionsBattery(
    'EncryptedBackend over ChunkedBackend over FileSystemBackend',
    () => _onDisk(
      (backend) => EncryptedBackend(
        inner: ChunkedBackend(inner: backend),
        encryptor: FakeEncryptor(),
        keyResolver: const FixedKeyResolver('conditions-key'),
      ),
    ),
    conditions: true,
  );
  runMoveBucketBattery('InMemoryBackend', InMemoryBackend.new);
  runMoveBucketBattery(
    'ChunkedBackend over InMemoryBackend',
    () => ChunkedBackend(inner: InMemoryBackend(), chunkSize: 64 * 1024),
  );
  runLegacyPairBattery('InMemoryBackend (runner)', () {
    final memory = InMemoryBackend();
    return (
      stack: memory,
      plant: (String key, Uint8List bytes) async => memory.plant(key, bytes),
      readable: true,
    );
  });
}
