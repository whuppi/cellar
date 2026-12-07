import 'dart:typed_data';

import 'package:cellar/cellar_lowlevel.dart';
import 'package:cellar/src/decorators/chunked/chunk_records.dart';

import '../batteries/checksum_battery.dart';
import 'atomic_backend.dart';
import 'fake_encryptor.dart';
import 'faulty_backend.dart';
import 'in_memory_backend.dart';

/// The chunk size the stacks use, so an object of a few hundred bytes is
/// several chunks long.
const int checksumChunkSize = 64;

/// Changes one byte of the last chunk record of [key] in [records], the store
/// under a chunk layer, and nothing else: a damaged sector under one chunk.
Future<void> flipChunkRecord(StorageBackend records, String key) async {
  String? last;
  var lastIndex = -1;
  for (final info in await records.list('')) {
    final owner = chunkRecordOwner(info.key);
    if (owner == null || owner.key != key) continue;
    if (owner.index > lastIndex) {
      lastIndex = owner.index;
      last = info.key;
    }
  }
  if (last == null) throw StateError('$key has no chunk record to damage');
  final bytes = Uint8List.fromList(await records.read(last));
  bytes[bytes.length ~/ 2] ^= 0xFF;
  await records.write(last, bytes);
}

/// A stack that needs no platform, with the name its battery gets.
typedef PureChecksumStack = ({
  String label,
  ChecksumStack Function() create,
  bool encrypts,
});

/// [inner] under the encryption layer, with chunks of the stacks' size.
EncryptedBackend encryptedForChecksum(StorageBackend inner) => EncryptedBackend(
  inner: inner,
  encryptor: FakeEncryptor(streamChunkSize: checksumChunkSize),
  keyResolver: const FixedKeyResolver('checksum'),
);

/// A [ChunkedBackend] over an [InMemoryBackend], or over an [AtomicBackend]
/// when [atomic] is set, under the encryption layer when [encrypted] is set.
ChecksumStack chunkedChecksumStack({
  required bool atomic,
  required bool encrypted,
}) {
  final memory = InMemoryBackend();
  final FaultyBackend backing = atomic
      ? AtomicBackend(memory)
      : FaultyBackend(memory);
  return (
    open: ({required checksum, required verifyReads}) {
      final chunked = ChunkedBackend(
        backing: backing,
        chunkSize: checksumChunkSize,
        checksum: checksum,
        verifyReads: verifyReads,
      );
      return encrypted ? encryptedForChecksum(chunked) : chunked;
    },
    corrupt: (key) => flipChunkRecord(memory, key),
    holdNextBodyRead: () =>
        backing.holdNextRead((k) => !k.endsWith(ChunkedBackend.manifestSuffix)),
  );
}

/// Every stack of the chunk layer that needs no platform: the runners of both
/// worlds run the checksum battery over each.
final List<PureChecksumStack> pureChecksumStacks = [
  for (final encrypted in [false, true])
    for (final atomic in [false, true])
      (
        label:
            '${encrypted ? 'EncryptedBackend over ' : ''}ChunkedBackend over '
            '${atomic ? 'a chunk store' : 'InMemory'}',
        create: () =>
            chunkedChecksumStack(atomic: atomic, encrypted: encrypted),
        encrypts: encrypted,
      ),
];
