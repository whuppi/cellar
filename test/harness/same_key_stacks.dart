import 'package:cellar/cellar_lowlevel.dart';

import '../batteries/same_key_battery.dart';
import 'atomic_backend.dart';
import 'fake_encryptor.dart';
import 'faulty_backend.dart';
import 'in_memory_backend.dart';

Future<void> _nothing() async {}

/// The chunk size the stacks use, so an object of a few hundred bytes is
/// several chunks long.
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
);

/// A [ChunkedBackend] over an [InMemoryBackend], and over an [AtomicBackend]
/// when [atomic] is set.
InstrumentedSameKeyStack chunkedSameKeyStack({
  required bool atomic,
  bool checksum = false,
}) {
  final memory = InMemoryBackend();
  final backing = atomic ? AtomicBackend(memory) : FaultyBackend(memory);
  final chunked = ChunkedBackend(
    inner: backing,
    chunkSize: sameKeyChunkSize,
    checksum: checksum,
  );
  return (
    backend: chunked,
    checkResidue: chunkResidueCheck(chunked, () async {
      return [for (final info in await memory.list('')) info.key];
    }),
    holdNextWriteStreamEnd: null,
    holdNextRangeRead: null,
    holdNextDeletePrefix: backing.holdNextDeletePrefix,
  );
}

/// An [EncryptedBackend] over [inner], with a [FaultyBackend] between them so
/// the encrypted layer's calls to its inner backend can be held.
InstrumentedSameKeyStack encryptedSameKeyStack(InstrumentedSameKeyStack inner) {
  final faulty = FaultyBackend(inner.backend);
  return (
    backend: EncryptedBackend(
      inner: faulty,
      encryptor: FakeEncryptor(streamChunkSize: sameKeyEncryptionChunkSize),
      keyResolver: const FixedKeyResolver('same-key'),
    ),
    checkResidue: inner.checkResidue,
    holdNextWriteStreamEnd: faulty.holdNextWriteStreamEnd,
    holdNextRangeRead: faulty.holdNextReadRange,
    holdNextDeletePrefix: inner.holdNextDeletePrefix,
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
    'ChunkedBackend over InMemory',
    () => chunkedSameKeyStack(atomic: false),
    serialisesStreams: false,
    holdsPrefixDelete: true,
  );
  runSameKeyBattery(
    'ChunkedBackend over a chunk store',
    () => chunkedSameKeyStack(atomic: true),
    serialisesStreams: false,
    holdsPrefixDelete: true,
  );
  // The manifest's checksum changes no same-key result.
  runSameKeyBattery(
    'ChunkedBackend over InMemory with a checksum',
    () => chunkedSameKeyStack(atomic: false, checksum: true),
    serialisesStreams: false,
    holdsPrefixDelete: true,
  );
  runSameKeyBattery(
    'ChunkedBackend over a chunk store with a checksum',
    () => chunkedSameKeyStack(atomic: true, checksum: true),
    serialisesStreams: false,
    holdsPrefixDelete: true,
  );
  for (final (name, inner, holdsPrefixDelete)
      in <(String, InstrumentedSameKeyStack Function(), bool)>[
        ('InMemory', memorySameKeyStack, false),
        (
          'ChunkedBackend over InMemory',
          () => chunkedSameKeyStack(atomic: false),
          true,
        ),
        (
          'ChunkedBackend over a chunk store',
          () => chunkedSameKeyStack(atomic: true),
          true,
        ),
      ]) {
    runSameKeyBattery(
      'EncryptedBackend over $name',
      () => encryptedSameKeyStack(inner()),
      serialisesStreams: true,
      holdsStreamEnd: true,
      holdsRangeRead: true,
      holdsPrefixDelete: holdsPrefixDelete,
      encrypts: true,
    );
  }
}
