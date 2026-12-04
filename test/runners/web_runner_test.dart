/// Runs the IDENTICAL batteries as native_runner_test.dart, in a real
/// Chrome — plus the suites only a browser can host: conformance over
/// real IndexedDB, Blob-URL materialization, and database files.
///
/// Run with `dart test -p chrome test/runners/web_runner_test.dart`
/// (never `flutter test --platform chrome` — see dart_test.yaml).
@TestOn('browser')
library;

import 'dart:typed_data';

import 'package:test/test.dart';

import '../batteries/cellar_battery.dart';
import '../batteries/changes_battery.dart';
import '../batteries/chunk_records_battery.dart';
import '../batteries/chunked_atomic_battery.dart';
import '../batteries/chunked_battery.dart';
import '../batteries/chunked_commit_battery.dart';
import '../batteries/conformance_battery.dart';
import '../batteries/core_battery.dart';
import '../batteries/encrypted_battery.dart';
import '../batteries/key_namespace_battery.dart';
import '../batteries/legacy_pair_battery.dart';
import '../batteries/move_bucket_battery.dart';
import '../batteries/scope_battery.dart';
import '../batteries/stack_battery.dart';
import '../harness/atomic_backend.dart';
import '../harness/capability_wrapper.dart';
import '../harness/fake_encryptor.dart';
import '../harness/in_memory_backend.dart';
import '../harness/planted_objects.dart';
import '../platform/web/database_file_battery.dart';
import '../platform/web/indexed_db_blob_battery.dart';
import '../platform/web/indexed_db_commit_battery.dart';

import 'package:cellar/cellar_lowlevel.dart';

void main() {
  // ── The same contract runs, byte-identical to the VM ──
  runStorageBackendConformance('InMemoryBackend', create: InMemoryBackend.new);
  runStorageBackendConformance(
    'ChunkedBackend over InMemory',
    create: () =>
        ChunkedBackend(backing: InMemoryBackend(), chunkSize: 64 * 1024),
  );
  runStorageBackendConformance(
    'ChunkedBackend over a wrapper that hides a chunk store',
    create: () => ChunkedBackend(
      backing: CapabilityWrapper(AtomicBackend(InMemoryBackend())),
      chunkSize: 64 * 1024,
    ),
  );
  runStorageBackendConformance(
    'ChunkedBackend over a chunk store',
    create: () => ChunkedBackend(
      backing: AtomicBackend(InMemoryBackend()),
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

  // ── The same feature batteries ──
  runCoreBattery();
  runScopeBattery();
  runChunkRecordsBattery();
  runChunkedBattery();
  runChunkedAtomicBattery();
  runChunkedCommitBattery();
  runEncryptedBattery();
  runCellarBattery();
  runChangesBattery();
  runStackBattery();

  // ── Browser-only: the substrate a VM cannot host ──
  var dbCounter = 0;
  runStorageBackendConformance(
    'IndexedDbBackend',
    create: () => IndexedDbBackend(dbName: 'cellar_conformance_${dbCounter++}'),
    supportsMaterialize: true,
  );
  runKeyNamespaceBattery(
    'IndexedDbBackend',
    () => IndexedDbBackend(dbName: 'cellar_namespace_${dbCounter++}'),
    databaseFiles: true,
  );
  runMoveBucketBattery(
    'IndexedDbBackend',
    () => IndexedDbBackend(dbName: 'cellar_move_bucket_${dbCounter++}'),
  );
  runLegacyPairBattery('IndexedDbBackend', () {
    final backend = IndexedDbBackend(dbName: 'cellar_legacy_${dbCounter++}');
    return (
      stack: backend,
      plant: (String key, Uint8List bytes) =>
          plantChunkedObject(backend.backing, key, bytes),
      readable: true,
    );
  });
  runIndexedDbBlobBattery();
  runIndexedDbCommitBattery();
  runDatabaseFileBattery();
}
