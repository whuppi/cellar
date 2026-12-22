/// What the committed fixtures under `test/fixtures/compat/` cover. A release tag
/// maps to the native stacks its real code writes a store under; the generator
/// (`tool/compat/make_fixtures.dart`), the fixture battery and the fixture guards
/// all read this one table.
library;

/// The stacks each release tag's fixtures cover, by tag name. A tag listed here
/// has fixtures for every stack in its list, for every seed in [fixtureSeeds].
const Map<String, List<String>> compatTagStacks = {
  'v1.0.0': ['plain', 'chunked', 'encrypted'],
};

/// The seeds of the committed fixtures, 1 to 8.
const List<int> fixtureSeeds = [1, 2, 3, 4, 5, 6, 7, 8];

/// The ops each committed fixture holds: the release writes ops 0 to 149, and
/// today's code continues them to 299 in the battery.
const int fixtureReleaseOps = 150;
const int fixtureTotalOps = 300;
