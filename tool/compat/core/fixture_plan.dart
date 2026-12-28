/// The committed compat fixtures as one list of runs: each stack of each tag, each
/// seed of that stack, and the mix that run names. The generator
/// (`tool/compat/make_fixtures.dart`), the committed-fixtures battery, the tag-side
/// driver and the guards all read this list, so no two of them can draw a seed
/// with different mixes.
library;

import 'fixture_stacks.dart';
import 'ops.dart';

/// The mixes a committed seed may name, by the name the driver reads from
/// `CELLAR_COMPAT_MIX`.
const Map<String, OpMix> compatMixes = {
  'fixture': fixtureOpMix,
  'edge': edgeOpMix,
  'edgeSealed': sealedEdgeOpMix,
  'chunk64': chunk64OpMix,
  'chunkEnc': chunkEncOpMix,
  'oneChunk': oneChunkOpMix,
};

/// The name of the mix a run draws by: [seed] names it through the seed sets of
/// `fixture_stacks.dart`, except that the edge seeds of an `encrypted` store of
/// [api] 2 draw the smaller bodies of `edgeSealed`. Throws for a seed in no set,
/// which has no committed fixture.
String mixNameOf(int api, String stack, int seed) {
  if (fixtureSeeds.contains(seed)) return 'fixture';
  if (edgeSeeds.contains(seed)) {
    return api == 2 && stack == 'encrypted' ? 'edgeSealed' : 'edge';
  }
  if (chunk64Seeds.contains(seed)) return 'chunk64';
  if (chunkEncSeeds.contains(seed)) return 'chunkEnc';
  if (oneChunkSeeds.contains(seed)) return 'oneChunk';
  throw ArgumentError.value(seed, 'seed', 'is in no committed seed set');
}

/// The mix of [mixNameOf].
OpMix opMixOf(int api, String stack, int seed) =>
    compatMixes[mixNameOf(api, stack, seed)]!;

/// One committed run: the tag and stack it runs under, its seed, and the name of
/// the mix that seed draws by.
final class FixtureJob {
  const FixtureJob(this.tag, this.stack, this.seed, this.mixName);

  final String tag;
  final String stack;
  final int seed;
  final String mixName;

  OpMix get mix => compatMixes[mixName]!;
}

/// Every committed run, in order: each tag, each stack of it in
/// `compatTagStacks`, each seed of that stack under that tag (`seedsOf`).
List<FixtureJob> fixturePlan() => [
  for (final tag in compatTagStacks.keys)
    for (final stack in compatTagStacks[tag]!)
      for (final seed in seedsOf(tag, stack))
        FixtureJob(
          tag,
          stack,
          seed,
          mixNameOf(compatTags[tag]!.api, stack, seed),
        ),
];
