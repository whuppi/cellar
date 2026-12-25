import 'dart:convert';

import 'package:cellar/backend.dart';
import 'package:cellar/src/backends/part_store/part_store_backend.dart'
    show partStoreFormatMarkKey, partStoreSettled;
import 'package:cellar/src/decorators/encrypted/encrypted_backend.dart'
    show encryptedBackendQueued;
import 'package:cellar/testing.dart' show MemoryPartStore;
import 'package:test/test.dart';

import '../batteries/same_key_battery.dart';
import 'fake_encryptor.dart';
import 'faulty_backend.dart';
import 'in_memory_backend.dart';

Future<void> _nothing() async {}

/// The part size the stacks use, so an object of a few hundred bytes is
/// several parts long.
const int sameKeyChunkSize = 64;

/// The encryption chunk size the encrypted stacks use, for the same reason.
const int sameKeyEncryptionChunkSize = 64;

/// A plain [InMemoryBackend].
InstrumentedSameKeyStack memorySameKeyStack() => (
  backend: InMemoryBackend(),
  checkResidue: _nothing,
  holdNextWriteStreamEnd: null,
  holdNextRangeRead: null,
  holdNextDeletePrefix: null,
  queued: null,
);

/// The check a part-store stack runs after each scenario: no generation holds
/// a part that no record names, and every record's parts exist as it names
/// them.
Future<void> Function() partResidueCheck(
  PartStoreBackend backend,
  MemoryPartStore store,
) => () async {
  await partStoreSettled(backend);
  final named = <String, int>{};
  for (final key in store.recordKeys) {
    if (key == partStoreFormatMarkKey) continue;
    final record = await store.readRecord(key);
    if (record == null) continue;
    final raw = (jsonDecode(utf8.decode(record.value)) as Map)
        .cast<String, Object?>();
    named[raw['generation']! as String] = raw['partCount']! as int;
  }
  for (final generation in store.partGenerations) {
    final expected = named[generation];
    if (expected == null) {
      fail('generation $generation holds parts that no record names');
    }
    expect(store.partIndices(generation), [
      for (var i = 0; i < expected; i++) i,
    ], reason: 'the parts of $generation are the ones its record names');
  }
};

/// A [PartStoreBackend] over a [MemoryPartStore].
InstrumentedSameKeyStack chunkedSameKeyStack({bool checksum = false}) {
  final store = MemoryPartStore(maxValueBytes: 64 * 1024);
  final backend = PartStoreBackend(
    store: store,
    partSize: sameKeyChunkSize,
    checksum: checksum,
  );
  return (
    backend: backend,
    checkResidue: partResidueCheck(backend, store),
    holdNextWriteStreamEnd: null,
    holdNextRangeRead: null,
    holdNextDeletePrefix: null,
    queued: null,
  );
}

/// Whether the battery's prefix-delete hook is offered: the engine has no
/// hold in its deletePrefix to reach.
const bool chunkStackHoldsPrefixDelete = false;

/// An [EncryptedBackend] over [inner], with a [FaultyBackend] between them so
/// the encrypted layer's calls to its inner backend can be held.
InstrumentedSameKeyStack encryptedSameKeyStack(InstrumentedSameKeyStack inner) {
  final faulty = FaultyBackend(inner.backend);
  final backend = EncryptedBackend(
    inner: faulty,
    encryptor: FakeEncryptor(streamChunkSize: sameKeyEncryptionChunkSize),
    keyResolver: const FixedKeyResolver('same-key'),
  );
  return (
    backend: backend,
    checkResidue: inner.checkResidue,
    holdNextWriteStreamEnd: faulty.holdNextWriteStreamEnd,
    holdNextRangeRead: faulty.holdNextReadRange,
    holdNextDeletePrefix: inner.holdNextDeletePrefix,
    queued: (key, count) => encryptedBackendQueued(backend, key, count),
  );
}

/// Runs the same-key battery over every stack that needs no platform: the
/// runners of both worlds call it.
void runPureSameKeyBatteries() {
  runSameKeyBattery(
    'InMemoryBackend',
    memorySameKeyStack,
    serialisesStreams: false,
    reportsProgress: false,
  );
  runSameKeyBattery(
    'PartStoreBackend over MemoryPartStore',
    chunkedSameKeyStack,
    serialisesStreams: false,
    holdsPrefixDelete: chunkStackHoldsPrefixDelete,
  );
  runSameKeyBattery(
    'PartStoreBackend over MemoryPartStore with a checksum',
    () => chunkedSameKeyStack(checksum: true),
    serialisesStreams: false,
    holdsPrefixDelete: chunkStackHoldsPrefixDelete,
  );
  for (final (name, inner, holdsPrefixDelete)
      in <(String, InstrumentedSameKeyStack Function(), bool)>[
        ('InMemory', memorySameKeyStack, false),
        (
          'PartStoreBackend over MemoryPartStore',
          chunkedSameKeyStack,
          chunkStackHoldsPrefixDelete,
        ),
      ]) {
    runSameKeyBattery(
      'EncryptedBackend over $name',
      () => encryptedSameKeyStack(inner()),
      serialisesStreams: false,
      holdsStreamEnd: false,
      holdsRangeRead: true,
      holdsPrefixDelete: holdsPrefixDelete,
      encrypts: true,
    );
  }
}
