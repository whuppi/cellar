/// The runs of the encrypted web stack. Its ciphertext does not compress, so each
/// run is planned under a body limit, and its store is still written whole: the
/// generator never cuts a dump. The limit of every run is written in its expected
/// file. A body of 4 MiB (today's second part) is not in this stack: its ciphertext
/// is over the size cap of one file; the plain web stack holds it.
library;

import 'fixture_stacks.dart';
import 'ops.dart';

/// The largest body any run of the encrypted web stack writes, in bytes.
const int webEncryptedMaxBody = 200000;

/// The op mix of the seeded run: every size is under the limit.
const OpMix webEncryptedMix = OpMix(
  maxBody: webEncryptedMaxBody,
  sizes: [0, 1, 7, 64, 300, 65535, 65536, 65537, 100000],
);

/// The ops of the run [seed] of the encrypted web stack, in order.
List<Op> webEncryptedPlan(int seed) => switch (seed) {
  1 => const [
    WriteOp('e/empty', 0, 1, null, {}),
    WriteOp('e/small', 100, 2, 'text/plain', {'name': 'small'}),
    WriteOp('e/one', 65536, 3, null, {}),
    WriteOp('c/d', 10, 4, null, {}),
    CopyOp('e/one', 'e/copy'),
    CopyOp('e/empty', 'c'),
    ReadOp('e/empty'),
    ReplaceMetadataOp('e/small', 'text/x', {'k': 'v'}),
    HeadOp('e/small'),
    ListKeysOp(''),
  ],
  2 => const [
    WriteOp('f/many', 200000, 5, null, {}),
    WriteStreamOp('f/streamed', 130000, 6, 7, 'application/octet-stream', {
      'n': '1',
    }),
    MoveOp('f/many', 'f/moved'),
    ReadOp('f/moved'),
    ListKeysOp('f/'),
  ],
  3 => const [
    WriteOp('g/x', 150000, 7, null, {}),
    WriteOp('g/x', 1000, 8, 'c/t', {'m': 'short'}),
    WriteStreamOp('g/y', 70000, 9, 65536, null, {}),
    CopyOp('g/x', 'g/z'),
    ReadOp('g/x'),
  ],
  4 => const [
    WriteStreamOp('h/s', 66000, 10, 1, 'a/b', {'a': '1', 'b': 'two words'}),
    WriteStreamOp('h/one', 65536, 11, 64, null, {}),
    DeleteOp('h/s'),
    HeadOp('h/one'),
    ReplaceMetadataOp('h/one', null, {}),
    ListKeysOp('h/'),
  ],
  5 => generateOps(5, 60, mix: webEncryptedMix),
  // Only under an api 2 tag (`seedsOfApi`): the run the native stack holds too.
  _ when oneChunkSeeds.contains(seed) => generateOps(
    seed,
    fixtureReleaseOps,
    mix: oneChunkOpMix,
  ),
  _ => throw ArgumentError.value(seed, 'seed', 'is in no encrypted web run'),
};

/// The table of cases the encrypted web stack must hold, each with the test that
/// finds it in the plans. The guard checks every row, and the generator prints it.
final List<(String, bool Function(List<Op>))> webEncryptedCases = [
  ('empty body', (ops) => ops.any((o) => o is WriteOp && o.size == 0)),
  (
    'less than one chunk',
    (ops) => ops.any((o) => o is WriteOp && o.size > 0 && o.size < 65536),
  ),
  (
    'exactly one chunk',
    (ops) => ops.any((o) => o is WriteOp && o.size == 65536),
  ),
  (
    'several chunks',
    (ops) => ops.any((o) => o is WriteOp && o.size > 65536 * 2),
  ),
  ('streamed', (ops) => ops.any((o) => o is WriteStreamOp)),
  (
    'metadata and content type',
    (ops) => ops.any((o) => o is ReplaceMetadataOp && o.metadata.isNotEmpty),
  ),
  ('copy', (ops) => ops.any((o) => o is CopyOp)),
  ('move', (ops) => ops.any((o) => o is MoveOp)),
  ('overwrite by a shorter body', (ops) => _overwritesShorter(ops)),
  (
    'copy from an unreadable empty body onto a conflicting key (known defect D4)',
    (ops) => _conflictingCopyOfEmpty(ops),
  ),
];

/// Whether a write of a key is followed by a shorter write of the same key.
bool _overwritesShorter(List<Op> ops) {
  for (var i = 0; i < ops.length; i++) {
    final first = ops[i];
    if (first is! WriteOp) continue;
    for (final later in ops.skip(i + 1)) {
      if (later is WriteOp &&
          later.key == first.key &&
          later.size < first.size) {
        return true;
      }
    }
  }
  return false;
}

/// Whether an empty write is copied onto a key that is a folder of an object.
bool _conflictingCopyOfEmpty(List<Op> ops) {
  final empties = {
    for (final op in ops)
      if (op is WriteOp && op.size == 0) op.key,
  };
  return ops.any(
    (o) =>
        o is CopyOp &&
        empties.contains(o.from) &&
        ops.any((w) => w is WriteOp && w.key.startsWith('${o.to}/')),
  );
}
