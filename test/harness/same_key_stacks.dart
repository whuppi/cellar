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

/// A plain [InMemoryBackend].
SameKeyStack memorySameKeyStack() => (
  backend: InMemoryBackend(),
  checkResidue: _nothing,
  holdNextUpdateMetadata: null,
);

/// A [ChunkedBackend] over an [InMemoryBackend], and over an [AtomicBackend]
/// when [atomic] is set.
SameKeyStack chunkedSameKeyStack({required bool atomic}) {
  final memory = InMemoryBackend();
  final chunked = ChunkedBackend(
    backing: atomic ? AtomicBackend(memory) : memory,
    chunkSize: sameKeyChunkSize,
  );
  return (
    backend: chunked,
    checkResidue: chunkResidueCheck(chunked, () async {
      return [for (final info in await memory.list('')) info.key];
    }),
    holdNextUpdateMetadata: null,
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
  );
  runSameKeyBattery(
    'ChunkedBackend over a chunk store',
    () => chunkedSameKeyStack(atomic: true),
    serialisesStreams: false,
  );
  for (final (name, inner) in <(String, SameKeyStack Function())>[
    ('InMemory', memorySameKeyStack),
    ('ChunkedBackend over InMemory', () => chunkedSameKeyStack(atomic: false)),
    (
      'ChunkedBackend over a chunk store',
      () => chunkedSameKeyStack(atomic: true),
    ),
  ]) {
    runSameKeyBattery(
      'EncryptedBackend over $name',
      () => encryptedSameKeyStack(inner()),
      serialisesStreams: true,
      rangeReadsSurviveOverwrite: false,
      holdsMetadataStep: true,
    );
  }
}

/// An [EncryptedBackend] over [inner], with a [FaultyBackend] between them so
/// the encrypted layer's metadata step can be held.
SameKeyStack encryptedSameKeyStack(SameKeyStack inner) {
  final faulty = FaultyBackend(inner.backend);
  return (
    backend: EncryptedBackend(
      inner: faulty,
      encryptor: FakeEncryptor(),
      keyResolver: const FixedKeyResolver('same-key'),
    ),
    checkResidue: inner.checkResidue,
    holdNextUpdateMetadata: faulty.holdNextUpdateMetadata,
  );
}
