import 'dart:convert';
import 'dart:typed_data';

import 'package:cellar/backend.dart';

import '../batteries/checksum_battery.dart';
import 'fake_encryptor.dart';
import 'hold.dart';
import './forwarding_part_store.dart';

/// The part size the stacks use, so an object of a few hundred bytes is
/// several parts long.
const int checksumChunkSize = 64;

/// Changes one byte of the last part of [key], the store under the engine,
/// and nothing else: a damaged sector under one part.
Future<void> flipPartOf(ForwardingPartStore store, String key) async {
  final record = await store.readRecord(key);
  if (record == null) throw StateError('$key has no record to damage');
  final raw = (jsonDecode(utf8.decode(record.value)) as Map)
      .cast<String, Object?>();
  final generation = raw['generation']! as String;
  final partCount = raw['partCount']! as int;
  if (partCount == 0) throw StateError('$key has no part to damage');
  store.flipPartByte(generation, partCount - 1);
}

/// A [ForwardingPartStore] whose next part read can be held open.
final class _ChecksumPartStore extends ForwardingPartStore {
  _ChecksumPartStore() : super.memory(maxValueBytes: 64 * 1024);

  Hold? nextHold;

  @override
  Future<Uint8List?> readPart(
    String generation,
    int index, {
    int start = 0,
    int? length,
  }) async {
    final hold = nextHold;
    if (hold != null) {
      nextHold = null;
      await hold.arrive();
    }
    return super.readPart(generation, index, start: start, length: length);
  }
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

/// A [PartStoreBackend] over one shared [ForwardingPartStore], under the
/// encryption layer when [encrypted] is set.
ChecksumStack chunkedChecksumStack({required bool encrypted}) {
  final store = _ChecksumPartStore();
  return (
    open: ({required checksum, required verifyReads}) {
      final chunked = PartStoreBackend(
        store: store,
        partSize: checksumChunkSize,
        checksum: checksum,
        verifyReads: verifyReads,
      );
      return encrypted ? encryptedForChecksum(chunked) : chunked;
    },
    corrupt: (key) => flipPartOf(store, key),
    holdNextBodyRead: () {
      final hold = Hold();
      store.nextHold = hold;
      return hold;
    },
  );
}

/// Every stack of the part-store engine that needs no platform: the runners
/// of both worlds run the checksum battery over each.
final List<PureChecksumStack> pureChecksumStacks = [
  for (final encrypted in [false, true])
    (
      label:
          '${encrypted ? 'EncryptedBackend over ' : ''}PartStoreBackend over '
          'MemoryPartStore',
      create: () => chunkedChecksumStack(encrypted: encrypted),
      encrypts: encrypted,
    ),
];
