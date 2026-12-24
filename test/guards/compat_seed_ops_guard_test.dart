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

/// The op lines of seeds 1 to 8 (150 ops each): the line count, and the 32-bit
/// FNV-1a hash of the text `"<seed> <op>\n"` in order.
const int _baselineLines = 1200;
const int _baselineFnv1a32 = 0x442afcca;

int _fnv1a32(String text) {
  var hash = 0x811c9dc5;
  for (final unit in text.codeUnits) {
    hash ^= unit;
    hash = (hash * 0x01000193) & 0xffffffff;
  }
  return hash;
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
          mix: opMixOfSeed(seed),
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

  test('the edge seeds are their own set, drawn by the edge mix', () {
    expect(fixtureSeeds.where(edgeSeeds.contains), isEmpty);
    for (final seed in edgeSeeds) {
      expect(identical(opMixOfSeed(seed), edgeOpMix), isTrue, reason: '$seed');
    }
    for (final seed in fixtureSeeds) {
      expect(
        identical(opMixOfSeed(seed), fixtureOpMix),
        isTrue,
        reason: '$seed',
      );
    }
  });
}
