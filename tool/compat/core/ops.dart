/// The operations a seeded run applies, described by numbers: a body is
/// [bodyOf] of a size and a salt, never stored bytes.
library;

import 'dart:typed_data';

import 'rng.dart';

/// The keys a run draws from. Their alphabet is the intersection of what both
/// API generations accept, so the generator never makes a key either refuses:
/// today's `validateKey` (`lib/src/rules/key_validation.dart`, line 16 and lines
/// 43 to 66) and 1.0.0's (`lib/src/core/key_validation.dart` at tag
/// v1.0.0, line 12 and from line 39) both take a segment of
/// `[a-zA-Z0-9][a-zA-Z0-9._-]*`, never `.` or `..`, joined by single `/`.
/// Today's write path also refuses a segment that ends in `.meta.json` or
/// contains `.cellar_write.` or `.cellar_tombstone.`
/// (`fileSystemOwnedSegmentRefusal`, `lib/src/rules/`
/// `reserved_key_names.dart`), so the pool never uses them. The chunked
/// layer's shapes (`__manifest`, `__g<n>__c<n>`) are reserved, so no key holds
/// `__`. Each segment is 1 to 8 characters and a key has at most three.
///
/// Several keys nest (`a` and `a/b`), so the writes collide the way a folder
/// does, and some use `.`, `-` and `_`, where escaping goes wrong.
const List<String> keyPool = [
  'a',
  'b',
  'c',
  'k1',
  'k2',
  'k3',
  'k4',
  'k5',
  'a.b',
  'k-1',
  'x_y',
  'a/b',
  'a/c',
  'b/k1',
  'b/k2',
  'c.d/e-f',
  'c/d.e',
  'a/b/c',
  'a/b_d',
  'k1/x.y',
  'x1/y2',
  'z9',
  'dir.sub/sub2',
  'd1-2',
  'e2',
  'k10/k11',
];

/// The content types a run picks from, null included.
const List<String?> contentTypes = [
  null,
  'text/plain',
  'application/octet-stream',
  'image/png',
];

/// The metadata names and values a run picks from.
const List<String> metadataNames = ['color', 'owner', 'note'];
const List<String> metadataValues = ['red', 'blue', '7', 'ab'];

/// The bytes of a body of [size] with [salt]: byte `i` is `(131 * i + salt)`
/// modulo 251, so a body is recomputed from its numbers.
Uint8List bodyOf(int size, int salt) {
  final bytes = Uint8List(size);
  for (var i = 0; i < size; i++) {
    bytes[i] = (131 * i + salt) % 251;
  }
  return bytes;
}

/// One operation of a run.
sealed class Op {
  const Op();

  /// The operation as one line of text: the same text for the same op on every
  /// compiler, so a pinned run can be compared.
  String describe();
}

/// A write of [bodyOf] of [size] and [salt] to [key].
final class WriteOp extends Op {
  const WriteOp(
    this.key,
    this.size,
    this.salt,
    this.contentType,
    this.metadata,
  );

  final String key;
  final int size;
  final int salt;
  final String? contentType;
  final Map<String, String> metadata;

  @override
  String describe() =>
      'write $key size=$size salt=$salt ${_typeMeta(contentType, metadata)}';
}

/// A write of the same body as [WriteOp], as chunks of [chunk] bytes.
final class WriteStreamOp extends Op {
  const WriteStreamOp(
    this.key,
    this.size,
    this.salt,
    this.chunk,
    this.contentType,
    this.metadata,
  );

  final String key;
  final int size;
  final int salt;
  final int chunk;
  final String? contentType;
  final Map<String, String> metadata;

  @override
  String describe() =>
      'writeStream $key size=$size salt=$salt chunk=$chunk '
      '${_typeMeta(contentType, metadata)}';
}

/// A read of [key].
final class ReadOp extends Op {
  const ReadOp(this.key);

  final String key;

  @override
  String describe() => 'read $key';
}

/// A head of [key].
final class HeadOp extends Op {
  const HeadOp(this.key);

  final String key;

  @override
  String describe() => 'head $key';
}

/// A delete of [key].
final class DeleteOp extends Op {
  const DeleteOp(this.key);

  final String key;

  @override
  String describe() => 'delete $key';
}

/// A copy of [from] to [to].
final class CopyOp extends Op {
  const CopyOp(this.from, this.to);

  final String from;
  final String to;

  @override
  String describe() => 'copy $from $to';
}

/// A move of [from] to [to].
final class MoveOp extends Op {
  const MoveOp(this.from, this.to);

  final String from;
  final String to;

  @override
  String describe() => 'move $from $to';
}

/// A replacement of all of [key]'s metadata and content type.
final class ReplaceMetadataOp extends Op {
  const ReplaceMetadataOp(this.key, this.contentType, this.metadata);

  final String key;
  final String? contentType;
  final Map<String, String> metadata;

  @override
  String describe() =>
      'replaceMetadata $key ${_typeMeta(contentType, metadata)}';
}

/// A listing of the keys under [prefix].
final class ListKeysOp extends Op {
  const ListKeysOp(this.prefix);

  final String prefix;

  @override
  String describe() => 'listKeys "$prefix"';
}

String _typeMeta(String? contentType, Map<String, String> metadata) {
  final names = metadata.keys.toList()..sort();
  final pairs = [for (final name in names) '$name=${metadata[name]}'];
  return 'type=${contentType ?? '-'} meta={${pairs.join(',')}}';
}

/// The weights of each kind of op in a run. A kind weighted 0 never comes up.
final class OpMix {
  const OpMix({
    this.write = 20,
    this.writeStream = 5,
    this.read = 25,
    this.head = 10,
    this.delete = 5,
    this.copy = 6,
    this.move = 5,
    this.replaceMetadata = 6,
    this.listKeys = 8,
    this.maxBody,
    this.keys,
    this.sizes,
    this.streamChunks,
  });

  final int write;
  final int writeStream;
  final int read;
  final int head;
  final int delete;
  final int copy;
  final int move;
  final int replaceMetadata;
  final int listKeys;

  /// The largest body a write draws, in bytes; null draws the full range of
  /// [generateOps]. A size over it is redrawn from the small sizes.
  final int? maxBody;

  /// The keys a write draws from; null draws [keyPool].
  final List<String>? keys;

  /// The body sizes a write draws from; null draws the size bands.
  final List<int>? sizes;

  /// The chunk sizes a writeStream draws from; null draws 1, 7, 64 and 65536.
  final List<int>? streamChunks;

  /// The kind of the next op, by the weights, from [rng].
  String pick(Rng rng) {
    final weights = <String, int>{
      'write': write,
      'writeStream': writeStream,
      'read': read,
      'head': head,
      'delete': delete,
      'copy': copy,
      'move': move,
      'replaceMetadata': replaceMetadata,
      'listKeys': listKeys,
    };
    final total = weights.values.fold(0, (sum, w) => sum + w);
    var ticket = rng.below(total);
    for (final entry in weights.entries) {
      if (ticket < entry.value) return entry.key;
      ticket -= entry.value;
    }
    throw StateError('an OpMix with no weight');
  }
}

/// The mix of the committed fixtures: bodies up to 256 KiB, so a fixture stays
/// small. The live runs use [OpMix] as it is, with bodies up to 4 MiB.
const OpMix fixtureOpMix = OpMix(maxBody: 262144);

/// The keys of the edge mix: upper-case keys with no lower-case twin (`aA`, `K1`,
/// `Z9`). No two keys or folder segments of a mix are equal in all but letter case
/// (`compat_mix_keys_guard_test.dart`), because a case-insensitive volume keeps
/// one file for both, so the fixture would depend on the machine that wrote it.
const List<String> edgeKeyPool = [
  'a',
  'b',
  'aA',
  'K1',
  'Z9',
  'a.b',
  'k-1',
  'x_y',
  'a/aA',
  'a/c',
  'K1/k-2',
];

/// The body sizes of the edge mix, on the default stacks (64 KiB chunks): one
/// byte either side of exactly 2 chunks, the 2-chunk body itself, and one body
/// over 3 chunks (many parts). Small bodies are in [chunk64Sizes] instead.
const List<int> edgeSizes = [131071, 131072, 131073, 196609];

/// The body sizes of the `chunked64` mix: the sizes a 64-byte chunk splits at
/// one byte either side of 1, 2 and 3 full chunks, and the tiny sizes.
const List<int> chunk64Sizes = [
  0,
  1,
  63,
  64,
  65,
  127,
  128,
  129,
  191,
  192,
  193,
  300,
];

/// The chunk size the encrypted stores of an api 2 tag are sealed in.
const int apiTwoChunkSize = 4096;

/// The edge sizes for the encrypted store of an api 2 tag, whose ciphertext does
/// not compress: [edgeSizes] at a quarter, in the same order, so a seed draws the
/// same ops. Each stays on the edge of [apiTwoChunkSize]: one byte either side of
/// exactly 8 chunks, the 8-chunk body itself, and one byte over 12 chunks.
const List<int> sealedEdgeSizes = [
  8 * apiTwoChunkSize - 1,
  8 * apiTwoChunkSize,
  8 * apiTwoChunkSize + 1,
  12 * apiTwoChunkSize + 1,
];

/// The second mix: its own keys and sizes, and a heavy writeStream weight so
/// the encrypted streamed writes come up in its seeds.
const OpMix edgeOpMix = OpMix(
  write: 20,
  writeStream: 25,
  read: 15,
  head: 5,
  delete: 5,
  copy: 6,
  move: 5,
  replaceMetadata: 4,
  listKeys: 4,
  keys: edgeKeyPool,
  sizes: edgeSizes,
  streamChunks: [7, 64, 65536],
);

/// [edgeOpMix] with [sealedEdgeSizes]. The long piece of a stream is a quarter too,
/// so a body still comes in as many pieces, each of several chunks.
const OpMix sealedEdgeOpMix = OpMix(
  write: 20,
  writeStream: 25,
  read: 15,
  head: 5,
  delete: 5,
  copy: 6,
  move: 5,
  replaceMetadata: 4,
  listKeys: 4,
  keys: edgeKeyPool,
  sizes: sealedEdgeSizes,
  streamChunks: [7, 64, 4 * apiTwoChunkSize],
);

/// The mix of the one-chunk seed of the encrypted stacks of api 2: an empty body,
/// one chunk of [apiTwoChunkSize], and one byte either side of it, each whole and
/// streamed.
const OpMix oneChunkOpMix = OpMix(
  write: 20,
  writeStream: 25,
  read: 15,
  head: 5,
  delete: 5,
  copy: 6,
  move: 5,
  replaceMetadata: 4,
  listKeys: 4,
  keys: edgeKeyPool,
  sizes: [0, apiTwoChunkSize - 1, apiTwoChunkSize, apiTwoChunkSize + 1],
  streamChunks: [7, 64, apiTwoChunkSize],
);

/// The mix of the `chunkedEncrypted` seeds: the 64-byte sizes and edge keys, with
/// writeStream heavy, since the streamed encrypted writes through the chunk layer
/// are what the old `encrypted-fs-streamed` store held.
const OpMix chunkEncOpMix = OpMix(
  write: 15,
  writeStream: 35,
  read: 12,
  head: 4,
  delete: 5,
  copy: 5,
  move: 4,
  replaceMetadata: 4,
  listKeys: 4,
  keys: edgeKeyPool,
  sizes: chunk64Sizes,
  streamChunks: [7, 64],
);

/// The mix of the `chunked64` seeds: the edge keys, the 64-byte sizes, and
/// writeStream chunks of 7 and 64 bytes (the 64-byte ones match the chunk).
const OpMix chunk64OpMix = OpMix(
  write: 20,
  writeStream: 25,
  read: 15,
  head: 5,
  delete: 5,
  copy: 6,
  move: 5,
  replaceMetadata: 4,
  listKeys: 4,
  keys: edgeKeyPool,
  sizes: chunk64Sizes,
  streamChunks: [7, 64],
);

/// The op list of a run: [count] ops drawn from [seed] by [mix]. A key that
/// the run has written and not removed is picked most of the time, so copies,
/// moves and deletes mostly hit a key that exists.
List<Op> generateOps(int seed, int count, {OpMix mix = const OpMix()}) {
  final rng = Rng(seed);
  final existing = <String>{};
  final ops = <Op>[];
  for (var i = 0; i < count; i++) {
    final op = _op(mix.pick(rng), rng, existing, mix);
    ops.add(op);
    switch (op) {
      case WriteOp(:final key):
      case WriteStreamOp(:final key):
        existing.add(key);
      case DeleteOp(:final key):
        existing.remove(key);
      case CopyOp(:final to):
        existing.add(to);
      case MoveOp(:final from, :final to):
        existing.remove(from);
        existing.add(to);
      case ReadOp() || HeadOp() || ReplaceMetadataOp() || ListKeysOp():
    }
  }
  return ops;
}

Op _op(String kind, Rng rng, Set<String> existing, OpMix mix) {
  switch (kind) {
    case 'write':
      return WriteOp(
        _anyKey(rng, mix.keys),
        _size(rng, mix),
        rng.below(251),
        rng.pick(contentTypes),
        _metadata(rng),
      );
    case 'writeStream':
      return WriteStreamOp(
        _anyKey(rng, mix.keys),
        _size(rng, mix),
        rng.below(251),
        rng.pick(mix.streamChunks ?? const [1, 7, 64, 65536]),
        rng.pick(contentTypes),
        _metadata(rng),
      );
    case 'read':
      return ReadOp(_keyOf(rng, existing, mix.keys));
    case 'head':
      return HeadOp(_keyOf(rng, existing, mix.keys));
    case 'delete':
      return DeleteOp(_keyOf(rng, existing, mix.keys));
    case 'copy':
      {
        final from = _keyOf(rng, existing, mix.keys);
        return CopyOp(from, _other(rng, from, mix.keys));
      }
    case 'move':
      {
        final from = _keyOf(rng, existing, mix.keys);
        return MoveOp(from, _other(rng, from, mix.keys));
      }
    case 'replaceMetadata':
      return ReplaceMetadataOp(
        _keyOf(rng, existing, mix.keys),
        rng.pick(contentTypes),
        _metadata(rng),
      );
    case 'listKeys':
      return ListKeysOp(rng.pick(const ['', 'a', 'a/', 'k', 'b/', 'dir/']));
  }
  throw StateError('no op kind $kind');
}

String _anyKey(Rng rng, List<String>? keys) => rng.pick(keys ?? keyPool);

/// A key that likely exists, or one from the pool, one time in seven.
String _keyOf(Rng rng, Set<String> existing, List<String>? keys) {
  if (existing.isEmpty || rng.chance(15)) return _anyKey(rng, keys);
  final sorted = existing.toList()..sort();
  return rng.pick(sorted);
}

String _other(Rng rng, String from, List<String>? keys) {
  while (true) {
    final to = _anyKey(rng, keys);
    if (to != from) return to;
  }
}

/// A size from the boundaries a run must hit: 0, 1, small, around the 64 KiB
/// chunk, and rarely around the 4 MiB part. A mix with [OpMix.sizes] draws from
/// them instead. A size over `mix.maxBody` is redrawn from the small sizes;
/// with no cap no draw is spent.
int _size(Rng rng, OpMix mix) {
  final sizes = mix.sizes;
  if (sizes != null) return rng.pick(sizes);
  final size = _sizeBand(rng);
  final maxBody = mix.maxBody;
  if (maxBody == null || size <= maxBody) return size;
  return rng.pick(const [0, 1, 7, 64, 300]);
}

int _sizeBand(Rng rng) {
  final band = rng.below(100);
  if (band < 70) return rng.pick(const [0, 1, 7, 64, 300]);
  if (band < 98) return rng.pick(const [65535, 65536, 65537, 100000]);
  return rng.pick(const [4194303, 4194304, 4194305]);
}

Map<String, String> _metadata(Rng rng) {
  final count = rng.below(4);
  final map = <String, String>{};
  for (var i = 0; i < count; i++) {
    map[rng.pick(metadataNames)] = rng.pick(metadataValues);
  }
  return map;
}
