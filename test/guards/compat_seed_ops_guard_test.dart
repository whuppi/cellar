/// Seeds 1 to 8 still draw the ops the committed fixtures were written with.
/// The fingerprint below was taken from the default mix before the edge mix
/// existed. A change to how the default mix draws changes it, and the committed
/// fixtures then no longer match their seeds.
///
/// The fingerprint is a 32-bit FNV-1a hash of the op text, plus its line count.
/// It is not a cryptographic hash: the package has no crypto dependency, and the
/// test only needs to catch a change to the draw, not an adversary.
library;

import 'package:test/test.dart';

import '../../tool/compat/core/fixture_plan.dart';
import '../../tool/compat/core/fixture_stacks.dart';
import '../../tool/compat/core/ops.dart';
import '../../tool/compat/core/web_encrypted_plan.dart';

/// The op lines of seeds 1 to 8 (150 ops each): the line count, and the 32-bit
/// FNV-1a hash of the text `"<seed> <op>\n"` in order.
const int _baselineLines = 1200;
const int _baselineFnv1a32 = 0x442afcca;

/// The same count and hash over every run of v1.0.0 that has ops, native and web,
/// each line with its stack in front.
const int _releaseLines = 26486;
const int _releaseFnv1a32 = 0x566947db;

int _fnv1a32(String text) {
  var hash = 0x811c9dc5;
  for (final unit in text.codeUnits) {
    hash ^= unit;
    hash = (hash * 0x01000193) & 0xffffffff;
  }
  return hash;
}

/// [op] with its lengths taken out: the body's, and the piece's a stream brings.
String _withoutLengths(Op op) =>
    op.describe().replaceAll(RegExp(r' (size|chunk)=\d+'), '');

/// The size of each body a store holds after [ops].
Iterable<int> _liveSizes(List<Op> ops) {
  final live = <String, int>{};
  for (final op in ops) {
    switch (op) {
      case WriteOp(:final key, :final size) ||
          WriteStreamOp(:final key, :final size):
        live[key] = size;
      case DeleteOp(:final key):
        live.remove(key);
      case CopyOp(:final from, :final to):
        if (live[from] case final size?) live[to] = size;
      case MoveOp(:final from, :final to):
        if (live.remove(from) case final size?) live[to] = size;
      case ReadOp() || HeadOp() || ReplaceMetadataOp() || ListKeysOp():
    }
  }
  return live.values;
}

void main() {
  test(
    'seeds 1 to 8 draw the ops the committed fixtures were written with',
    () {
      final buffer = StringBuffer();
      var lines = 0;
      for (final seed in fixtureSeeds) {
        final ops = generateOps(
          seed,
          fixtureReleaseOps,
          mix: opMixOf(1, 'plain', seed),
        );
        for (final op in ops) {
          buffer.write('$seed ${op.describe()}\n');
          lines++;
        }
      }
      expect(lines, _baselineLines);
      expect(_fnv1a32(buffer.toString()), _baselineFnv1a32);
    },
  );

  test('every run of v1.0.0 draws the ops its committed store holds', () {
    final text = StringBuffer();
    var lines = 0;
    for (final stack in [
      ...compatTagStacks['v1.0.0']!,
      ...compatWebTagStacks['v1.0.0']!,
    ]) {
      // The raw web run has no ops.
      if (stack == 'webRaw') continue;
      for (final seed in seedsOf('v1.0.0', stack)) {
        final ops = stack == 'webEncrypted'
            ? webEncryptedPlan(seed)
            : generateOps(seed, fixtureTotalOps, mix: opMixOf(1, stack, seed));
        for (final op in ops) {
          text.write('$stack $seed ${op.describe()}\n');
          lines++;
        }
      }
    }
    expect(lines, _releaseLines);
    expect(_fnv1a32(text.toString()), _releaseFnv1a32);
  });

  test('the edge seeds are their own set, drawn by the edge mix', () {
    expect(fixtureSeeds.where(edgeSeeds.contains), isEmpty);
    for (final seed in edgeSeeds) {
      expect(
        identical(opMixOf(1, 'plain', seed), edgeOpMix),
        isTrue,
        reason: '$seed',
      );
    }
    for (final seed in fixtureSeeds) {
      expect(
        identical(opMixOf(1, 'plain', seed), fixtureOpMix),
        isTrue,
        reason: '$seed',
      );
    }
  });

  group('the edge seeds of an api 2 encrypted store', () {
    final seeds = apiTwoSeeds.where(edgeSeeds.contains).toList();
    List<Op> opsOf(String stack, int seed) =>
        generateOps(seed, fixtureTotalOps, mix: opMixOf(2, stack, seed));

    test('only that stack has smaller bodies, and only in those seeds', () {
      expect(seeds, [101, 102, 103, 104]);
      for (final seed in seeds) {
        expect(mixNameOf(2, 'encrypted', seed), 'edgeSealed');
        expect(mixNameOf(2, 'plain', seed), 'edge');
        expect(mixNameOf(2, 'partStore', seed), 'edge');
        expect(mixNameOf(2, 'webPlain', seed), 'edge');
        expect(mixNameOf(1, 'encrypted', seed), 'edge');
      }
      expect(mixNameOf(2, 'encrypted', 1), 'fixture');
    });

    test('are the ops of the edge mix, each long length a quarter', () {
      for (final seed in seeds) {
        final whole = opsOf('plain', seed);
        final small = opsOf('encrypted', seed);
        expect(
          small.map(_withoutLengths).toList(),
          whole.map(_withoutLengths).toList(),
          reason: 'seed $seed draws other ops',
        );
        for (var i = 0; i < whole.length; i++) {
          final reason = 'seed $seed op $i: ${whole[i].describe()}';
          final (int, int) sizes;
          switch ((whole[i], small[i])) {
            case (final WriteOp a, final WriteOp b):
              sizes = (a.size, b.size);
            case (final WriteStreamOp a, final WriteStreamOp b):
              sizes = (a.size, b.size);
              final long = a.chunk == 65536;
              expect(b.chunk, long ? 16384 : a.chunk, reason: reason);
              if (long) {
                expect(
                  (b.size / b.chunk).ceil(),
                  (a.size / a.chunk).ceil(),
                  reason: '$reason comes in another number of pieces',
                );
              }
            default:
              continue;
          }
          // The one byte beside a boundary stays one byte.
          final boundary = (sizes.$1 / 65536).round() * 65536;
          expect(
            sizes.$2,
            boundary ~/ 4 + (sizes.$1 - boundary),
            reason: reason,
          );
        }
      }
    });

    test('each seed writes every edge of the chunk its store is sealed in', () {
      const chunk = apiTwoChunkSize;
      final edges = <String, bool Function(int size)>{
        'one byte under 8 chunks': (size) => size == 8 * chunk - 1,
        '8 chunks exactly': (size) => size == 8 * chunk,
        'one byte over 8 chunks': (size) => size == 8 * chunk + 1,
        'one byte over 12 chunks': (size) => size == 12 * chunk + 1,
      };
      for (final seed in seeds) {
        final released = opsOf('encrypted', seed).take(fixtureReleaseOps);
        final written = [
          for (final op in released)
            if (op is WriteOp) op.size,
        ];
        final streamed = [
          for (final op in released)
            if (op is WriteStreamOp) op.size,
        ];
        for (final MapEntry(key: edge, value: holds) in edges.entries) {
          final count = (
            written.where(holds).length,
            streamed.where(holds).length,
          );
          printOnFailure('seed $seed, $edge: $count');
          expect(count.$1 + count.$2, isPositive, reason: 'seed $seed: $edge');
        }
      }
    });

    test(
      'leave a store that fits its pack, for ciphertext does not shrink',
      () {
        for (final seed in seedsOfApi(2, 'encrypted')) {
          final released = opsOf('encrypted', seed).take(fixtureReleaseOps);
          expect(
            _liveSizes(released.toList()).fold(0, (sum, size) => sum + size),
            lessThan(480 * 1024),
            reason: 'seed $seed: a pack may be 512 KiB, its frames included',
          );
        }
      },
    );
  });

  test('each api 2 encrypted stack writes every edge of one chunk', () {
    const chunk = apiTwoChunkSize;
    for (final stack in ['encrypted', 'webEncrypted']) {
      final runs = [
        for (final seed in seedsOfApi(2, stack))
          stack == 'webEncrypted'
              ? webEncryptedPlan(seed)
              : generateOps(
                  seed,
                  fixtureReleaseOps,
                  mix: opMixOf(2, stack, seed),
                ),
      ];
      final missing = [
        for (final size in [0, chunk - 1, chunk, chunk + 1]) ...[
          if (!runs.any((r) => r.any((o) => o is WriteOp && o.size == size)))
            '$size bytes written whole',
          if (!runs.any(
            (r) => r.any((o) => o is WriteStreamOp && o.size == size),
          ))
            '$size bytes streamed',
          if (!runs.any((r) => _liveSizes(r).contains(size)))
            '$size bytes left in a store',
        ],
      ];
      expect(missing, isEmpty, reason: '$stack: no run holds $missing');
    }
  });
}
