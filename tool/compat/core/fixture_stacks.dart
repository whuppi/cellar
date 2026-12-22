/// What the committed fixtures under `test/fixtures/compat/` cover. A release tag
/// maps to the native stacks its real code writes a store under; the generator
/// (`tool/compat/make_fixtures.dart`), the fixture battery and the fixture guards
/// all read this one table.
library;

/// The stacks each release tag's fixtures cover, by tag name. A tag listed here
/// has fixtures for every stack in its list, for every seed in [fixtureSeeds].
const Map<String, List<String>> compatTagStacks = {
  'v1.0.0': ['plain', 'chunked', 'encrypted', 'chunked64', 'chunkedEncrypted'],
};

/// The seeds of the committed fixtures, 1 to 8, drawn by `fixtureOpMix`.
const List<int> fixtureSeeds = [1, 2, 3, 4, 5, 6, 7, 8];

/// The seeds of the edge fixtures, 101 to 108, drawn by `edgeOpMix`. A seed names
/// its mix (`mixNameOfSeed` in `fixture_plan.dart`): no seed is in two sets.
const List<int> edgeSeeds = [101, 102, 103, 104, 105, 106, 107, 108];

/// The seeds of the `chunked64` fixtures, 201 to 208, drawn by `chunk64OpMix`:
/// bodies of the sizes a 64-byte chunk must hold, which the default stacks never
/// write.
const List<int> chunk64Seeds = [201, 202, 203, 204, 205, 206, 207, 208];

/// The seeds of the `chunkedEncrypted` fixtures, 301 to 308, drawn by
/// `chunkEncOpMix`: the chunk layer under encryption, as the old `encrypted-fs`
/// stores were layered.
const List<int> chunkEncSeeds = [301, 302, 303, 304, 305, 306, 307, 308];

/// The seeds each stack's committed fixtures hold. The default stacks take the
/// fixture and edge seeds; `chunked64` and `chunkedEncrypted` take their own.
const Map<String, List<int>> stackSeeds = {
  'plain': [...fixtureSeeds, ...edgeSeeds],
  'chunked': [...fixtureSeeds, ...edgeSeeds],
  'encrypted': [...fixtureSeeds, ...edgeSeeds],
  'chunked64': chunk64Seeds,
  'chunkedEncrypted': chunkEncSeeds,
};

/// The ops each committed fixture holds: the release writes ops 0 to 149, and
/// today's code continues them to 299 in the battery.
const int fixtureReleaseOps = 150;
const int fixtureTotalOps = 300;
