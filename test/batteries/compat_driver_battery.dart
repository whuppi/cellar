/// The compat driver: seeded op runs checked against the model. Every runner
/// registers the same tests; a runner adds the backend it can build, through
/// [CompatBackendMaker], and names the command that replays one seed.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart';
import 'package:test/test.dart';

import '../../tool/compat/api_2/adapter.dart';
import '../../tool/compat/core/compat_store.dart';
import '../../tool/compat/core/ops.dart';
import '../../tool/compat/core/run.dart';
import '../../tool/compat/core/text.dart';
import '../harness/in_memory_backend.dart';
import '../harness/timeouts.dart';

/// The ops each seed runs.
const int compatOpCount = 300;

/// The highest seed a run may name. Every seed up to it is registered, and a
/// seed outside the run's set is skipped, since a browser suite learns its set
/// only once its tests run. A seed above this is refused by [parseCompatSeeds].
const int compatMaxSeed = 200;

/// The seed set a suite holds, read when its tests run.
typedef CompatSelection = Future<List<int>> Function();

/// The seeds a run holds when no spec is given: 1 to 4, and the rotating seed
/// when one is given.
const List<int> compatDefaultSeeds = [1, 2, 3, 4];

/// The seeds named by a spec. `N` is seeds 1 to N, `a..b` a range, `a,b,c` a
/// list. Throws [FormatException] for anything else.
List<int> parseCompatSeeds(String spec) {
  final text = spec.trim();
  if (text.contains('..')) {
    final ends = text.split('..');
    if (ends.length != 2) throw FormatException('not a range: "$spec"');
    final from = _seed(ends[0], spec);
    final to = _seed(ends[1], spec);
    if (from > to) throw FormatException('an empty range: "$spec"');
    return [for (var seed = from; seed <= to; seed++) seed];
  }
  if (text.contains(',')) {
    return [for (final part in text.split(',')) _seed(part, spec)];
  }
  final count = _seed(text, spec);
  return [for (var seed = 1; seed <= count; seed++) seed];
}

int _seed(String part, String spec) {
  final value = int.tryParse(part.trim());
  if (value == null || value < 1) {
    throw FormatException(
      '"$part" is not a seed (a whole number from 1) in "$spec"',
    );
  }
  if (value > compatMaxSeed) {
    throw FormatException(
      '"$part" is above the highest seed, $compatMaxSeed, in "$spec"',
    );
  }
  return value;
}

/// The seeds a run holds: the parsed [spec] when one is given; otherwise
/// [compatDefaultSeeds] and the [rotating] seed, when one is given. A seed is
/// never chosen from the clock, so a failure always replays.
List<int> compatSeedSet({required String spec, required String rotating}) {
  if (spec.trim().isNotEmpty) return parseCompatSeeds(spec);
  final seeds = [...compatDefaultSeeds];
  if (rotating.trim().isNotEmpty) {
    final extra = _seed(rotating, 'CELLAR_COMPAT_ROTATING=$rotating');
    if (!seeds.contains(extra)) seeds.add(extra);
  }
  return seeds;
}

/// The command that replays one seed, for a runner, as a function of the seed.
typedef CompatReplay = String Function(int seed);

/// A backend built for one seed, and the clean-up that removes what it made.
typedef CompatBackendMaker =
    Future<({StorageBackend backend, Future<void> Function() cleanUp})>
    Function(int seed);

/// The failure message for [divergence] at [seed]: the seed, the op index, and
/// the command that replays the seed.
String compatFailure({
  required String label,
  required int seed,
  required Divergence divergence,
  required CompatReplay replay,
}) =>
    '$label, seed $seed, op ${divergence.index}\n'
    '$divergence\n'
    'replay: ${replay(seed)}';

/// Runs seed [seed] on the backend [make] builds, and fails with the first
/// divergence from the model, or with unequal final dumps.
Future<void> runCompatSeed({
  required String label,
  required int seed,
  required CompatBackendMaker make,
  required CompatReplay replay,
}) async {
  final made = await make(seed);
  final cellar = Cellar.withBackends({
    'default': made.backend,
  }, defaultBucket: 'default');
  await cellar.open();
  final store = CellarCompatStore(cellar);
  try {
    final divergence = await compareToModel(
      store,
      generateOps(seed, compatOpCount),
    );
    if (divergence != null) {
      fail(
        compatFailure(
          label: label,
          seed: seed,
          divergence: divergence,
          replay: replay,
        ),
      );
    }
  } finally {
    await store.dispose();
    await made.backend.dispose();
    await made.cleanUp();
  }
}

/// Registers one test per seed up to [compatMaxSeed] for [label], the backend [make]
/// builds.
void registerCompatDriverTests({
  required String label,
  required CompatSelection selection,
  required CompatBackendMaker make,
  required CompatReplay replay,
}) {
  group('compat driver on $label', () {
    late List<int> selected;
    setUpAll(() async {
      selected = await selection();
    });
    for (var seed = 1; seed <= compatMaxSeed; seed++) {
      test(
        'seed $seed: $compatOpCount ops agree with the model and the final dumps match',
        () async {
          if (!selected.contains(seed)) {
            markTestSkipped('seed $seed is not in this run\'s seed set');
            return;
          }
          await runCompatSeed(
            label: label,
            seed: seed,
            make: make,
            replay: replay,
          );
        },
        timeout: t(60),
      );
    }
  });
}

/// A store that drops the metadata of every 50th write, silently: the red
/// sample that [compareToModel] must report.
final class _DroppingMetadataStore implements CompatStore {
  _DroppingMetadataStore(this._inner, {this.writeError});

  final CompatStore _inner;

  /// The error every write throws instead of writing, when set.
  final Object? writeError;
  int _writes = 0;

  bool _dropNow() => ++_writes % 50 == 0;

  @override
  Future<void> write(
    String key,
    Uint8List bytes, {
    String? contentType,
    Map<String, String> metadata = const {},
  }) async {
    if (writeError != null) throw writeError!;
    await _inner.write(
      key,
      bytes,
      contentType: contentType,
      metadata: _dropNow() ? const {} : metadata,
    );
  }

  @override
  Future<void> writeStream(
    String key,
    Iterable<Uint8List> chunks, {
    String? contentType,
    Map<String, String> metadata = const {},
  }) => _inner.writeStream(
    key,
    chunks,
    contentType: contentType,
    metadata: _dropNow() ? const {} : metadata,
  );

  @override
  Future<Uint8List?> read(String key) => _inner.read(key);

  @override
  Future<ObjectFacts?> head(String key) => _inner.head(key);

  @override
  Future<void> delete(String key) => _inner.delete(key);

  @override
  Future<void> copy(String from, String to) => _inner.copy(from, to);

  @override
  Future<void> move(String from, String to) => _inner.move(from, to);

  @override
  Future<void> replaceMetadata(
    String key, {
    String? contentType,
    required Map<String, String> metadata,
  }) =>
      _inner.replaceMetadata(key, contentType: contentType, metadata: metadata);

  @override
  Future<List<String>> listKeys(String prefix) => _inner.listKeys(prefix);

  @override
  Future<void> dispose() => _inner.dispose();
}

/// The tests every runner holds: the in-memory backend over the selected seeds, the pinned
/// text of seed 1's first ops, the hash vectors, the seed parser, and the red
/// samples. [replay] names the command for an in-memory failure.
void registerCompatSharedTests({
  required CompatSelection selection,
  required CompatReplay replay,
}) {
  registerCompatDriverTests(
    label: 'InMemoryBackend',
    selection: selection,
    make: (seed) async => (backend: InMemoryBackend(), cleanUp: () async {}),
    replay: replay,
  );

  group('compat generator, parser and checker', () {
    test('the hashes match their published vectors, and a pinned body hashes '
        'the same on every compiler', () {
      Uint8List text(String s) => Uint8List.fromList(utf8.encode(s));
      expect(
        murmur3x86_32(text('hello'), seed: 0).toRadixString(16),
        '248bfa47',
      );
      expect(
        murmur3x86_32(
          text('The quick brown fox jumps over the lazy dog'),
          seed: 0,
        ).toRadixString(16),
        '2e4ff723',
      );
      expect(fnv1a32(text('a')).toRadixString(16), 'e40c292c');
      expect(hashText(bodyOf(1000, 5)), 'fnv=e7c288af mur=951e534f');
    }, timeout: t(10));

    test('the first 20 ops of seed 1 are pinned as text', () {
      final ops = generateOps(1, 20).map((op) => op.describe()).toList();
      expect(ops.join('\n'), _pinnedSeedOne);
    }, timeout: t(10));

    test('a seed spec is N, a..b, or a comma list; the default is 1 to 4 plus '
        'the rotating seed', () {
      expect(parseCompatSeeds('3'), [1, 2, 3]);
      expect(parseCompatSeeds('2..4'), [2, 3, 4]);
      expect(parseCompatSeeds('1,5,9'), [1, 5, 9]);
      expect(compatSeedSet(spec: '', rotating: ''), [1, 2, 3, 4]);
      expect(compatSeedSet(spec: '', rotating: '77'), [1, 2, 3, 4, 77]);
      expect(compatSeedSet(spec: '', rotating: '2'), [1, 2, 3, 4]);
      expect(compatSeedSet(spec: '6', rotating: '77'), [1, 2, 3, 4, 5, 6]);
    });

    test('a bad seed spec is refused, never read as a seed set', () {
      expect(() => parseCompatSeeds('0'), throwsFormatException);
      expect(() => parseCompatSeeds('5..3'), throwsFormatException);
      expect(() => parseCompatSeeds('x'), throwsFormatException);
      expect(() => parseCompatSeeds('201'), throwsFormatException);
      expect(() => parseCompatSeeds('1..2..3'), throwsFormatException);
      expect(
        () => compatSeedSet(spec: '', rotating: '0'),
        throwsFormatException,
      );
    });

    test('a failure names the seed, the op index and the replay command', () {
      final message = compatFailure(
        label: 'InMemoryBackend',
        seed: 7,
        divergence: const Divergence(
          index: 12,
          description: 'head b',
          expected: 'absent',
          actual: 'info size=1',
        ),
        replay: (seed) =>
            'CELLAR_COMPAT_SEEDS=$seed dart test test/runners/native_runner_test.dart -n compat',
      );
      expect(message, contains('seed 7, op 12'));
      expect(
        message,
        contains(
          'replay: CELLAR_COMPAT_SEEDS=7 dart test test/runners/native_runner_test.dart -n compat',
        ),
      );
    });

    test('a store that drops the metadata of every 50th write is reported at '
        'the head that shows it', () async {
      // Write 50 drops the metadata of `b`; the head of `b` at index 50 is
      // the first op that can show it. Seed 1 is not used: it may overwrite
      // the key before any head or the final dump sees the loss.
      final ops = <Op>[
        for (var i = 0; i < 49; i++) const WriteOp('a', 1, 0, null, {}),
        const WriteOp('b', 10, 1, 'text/plain', {'color': 'red'}),
        const HeadOp('b'),
      ];
      final cellar = Cellar.withBackends({
        'default': InMemoryBackend(),
      }, defaultBucket: 'default');
      await cellar.open();
      final store = _DroppingMetadataStore(CellarCompatStore(cellar));
      try {
        final divergence = await compareToModel(store, ops);
        expect(divergence, isNotNull, reason: 'no divergence was reported');
        expect(divergence!.index, 50);
        expect(divergence.description, 'head b');
      } finally {
        await store.dispose();
      }
    }, timeout: t(60));

    test('a write the store fails with a cause shows the cause in the '
        'divergence, and its answer text stays as it was', () async {
      const ops = [WriteOp('a', 1, 0, null, {})];
      final cellar = Cellar.withBackends({
        'default': InMemoryBackend(),
      }, defaultBucket: 'default');
      await cellar.open();
      final store = _DroppingMetadataStore(
        CellarCompatStore(cellar),
        writeError: WriteError(
          'a',
          cause: StateError('Directory listing failed: /store/d11/'),
        ),
      );
      try {
        final divergence = await compareToModel(store, ops);
        expect(divergence, isNotNull, reason: 'no divergence was reported');
        expect(divergence!.actual, 'error WriteError');
        expect(divergence.actualDetail, contains('Directory listing failed'));
      } finally {
        await store.dispose();
      }
    });
  });
}

/// The first 20 ops of seed 1, as [Op.describe] writes them. The browser runs
/// the same test, so a difference between the two compilers fails it.
const String _pinnedSeedOne = '''
read x1/y2
write a/b size=64 salt=177 type=text/plain meta={color=blue,note=ab}
write k5 size=100000 salt=47 type=- meta={note=ab}
listKeys "b/"
delete k5
write k5 size=7 salt=69 type=- meta={note=blue,owner=7}
replaceMetadata a/b type=image/png meta={note=blue,owner=blue}
read k5
read b/k1
head k5
listKeys "k"
head a/b
copy a/b a/b_d
write c size=7 salt=201 type=image/png meta={}
writeStream dir.sub/sub2 size=1 salt=223 chunk=64 type=- meta={}
write k5 size=7 salt=76 type=application/octet-stream meta={}
head a/b_d
replaceMetadata dir.sub/sub2 type=image/png meta={color=ab,note=blue,owner=red}
read a/b
write k3 size=7 salt=191 type=- meta={color=red,note=red,owner=7}''';
