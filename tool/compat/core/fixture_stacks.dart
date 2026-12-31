/// What the committed fixtures under `test/fixtures/compat/` cover. A release tag
/// maps to the native stacks its real code writes a store under; the generator
/// (`tool/compat/make_fixtures.dart`), the fixture battery and the fixture guards
/// all read this one table.
library;

/// A release tag the committed fixtures cover: the api its code is driven through
/// (`tool/compat/api_<api>`), its native stacks and its web stacks.
final class CompatTag {
  const CompatTag({
    required this.api,
    required this.stacks,
    required this.webStacks,
  });

  final int api;
  final List<String> stacks;
  final List<String> webStacks;
}

/// The release tags with committed fixtures, by tag name. A release adds its row
/// here with its api and stacks; the generators, the batteries and the guards read
/// this table and nothing else about a tag.
const Map<String, CompatTag> compatTags = {
  'v1.0.0': CompatTag(
    api: 1,
    stacks: ['plain', 'chunked', 'encrypted', 'chunked64', 'chunkedEncrypted'],
    webStacks: ['webPlain', 'webChunk64', 'webEncrypted', 'webRaw'],
  ),
  'v2.0.0-dev.0': CompatTag(
    api: 2,
    stacks: ['plain', 'encrypted', 'partStore'],
    webStacks: ['webPlain', 'webEncrypted'],
  ),
};

/// The stacks each release tag's fixtures cover, by tag name. A tag listed here
/// has fixtures for every stack in its list, for every seed of [seedsOf].
final Map<String, List<String>> compatTagStacks = {
  for (final entry in compatTags.entries) entry.key: entry.value.stacks,
};

/// The seeds of an api 2 tag, for every stack: 1 to 4 and 101 to 104.
const List<int> apiTwoSeeds = [1, 2, 3, 4, 101, 102, 103, 104];

/// The seeds of the encrypted web stack, 1 to 5: the runs `webEncryptedPlan` names.
const List<int> webEncryptedSeeds = [1, 2, 3, 4, 5];

/// The seeds [stack] holds under [tag], by the tag's api.
List<int> seedsOf(String tag, String stack) =>
    seedsOfApi(compatTags[tag]!.api, stack);

/// The seeds [stack] holds under a tag of [api]: the sets of [stackSeeds] and
/// [webStackSeeds] for api 1. For api 2 every stack holds [apiTwoSeeds], or
/// [webEncryptedSeeds] in the encrypted web stack, and both encrypted stacks hold
/// [oneChunkSeeds] too.
List<int> seedsOfApi(int api, String stack) => switch ((api, stack)) {
  (1, _) => (stackSeeds[stack] ?? webStackSeeds[stack])!,
  (_, 'webEncrypted') => const [...webEncryptedSeeds, ...oneChunkSeeds],
  (_, 'encrypted') => const [...apiTwoSeeds, ...oneChunkSeeds],
  _ => apiTwoSeeds,
};

/// The seeds of the committed fixtures, 1 to 8, drawn by `fixtureOpMix`.
const List<int> fixtureSeeds = [1, 2, 3, 4, 5, 6, 7, 8];

/// The seeds of the edge fixtures, 101 to 108, drawn by `edgeOpMix`, or by
/// `sealedEdgeOpMix` in an encrypted store of api 2 (`mixNameOf` in
/// `fixture_plan.dart`). No seed is in two sets.
const List<int> edgeSeeds = [101, 102, 103, 104, 105, 106, 107, 108];

/// The seeds of the `chunked64` fixtures, 201 to 208, drawn by `chunk64OpMix`:
/// bodies of the sizes a 64-byte chunk must hold, which the default stacks never
/// write.
const List<int> chunk64Seeds = [201, 202, 203, 204, 205, 206, 207, 208];

/// The seeds of the `chunkedEncrypted` fixtures, 301 to 308, drawn by
/// `chunkEncOpMix`: the chunk layer under encryption, as the old `encrypted-fs`
/// stores were layered.
const List<int> chunkEncSeeds = [301, 302, 303, 304, 305, 306, 307, 308];

/// The seed of the encrypted stacks of api 2, native and web, drawn by
/// `oneChunkOpMix`: an empty body, and the sizes around one chunk. It is the
/// first seed from 401 whose store still holds each of them after the last op.
const List<int> oneChunkSeeds = [403];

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

/// The web stacks each release tag's IndexedDB fixtures cover, by tag name. The
/// release's web code builds them (`tool/compat/runner_web`), and each is written
/// as a dump, not a pack.
final Map<String, List<String>> compatWebTagStacks = {
  for (final entry in compatTags.entries) entry.key: entry.value.webStacks,
};

/// The seeds each web stack's fixtures hold. `webRaw` writes one fixed set of raw
/// records, so its only seed is 0 and names no op mix.
const Map<String, List<int>> webStackSeeds = {
  'webPlain': [...fixtureSeeds, ...edgeSeeds],
  'webChunk64': chunk64Seeds,
  // Four scripted runs and one seeded run, each under the body limit of its plan
  // (core/web_encrypted_plan.dart).
  'webEncrypted': webEncryptedSeeds,
  'webRaw': [0],
};
