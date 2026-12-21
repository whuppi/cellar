/// The compat driver: seeded op runs checked against the model. Every runner
/// registers the same tests; a runner adds the backend it can build, through
/// [CompatBackendMaker].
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

/// The seeds of a run, and the ops each seed runs.
const int compatSeedCount = 30;
const int compatOpCount = 300;

/// A backend built for one seed, and the clean-up that removes what it made.
typedef CompatBackendMaker =
    Future<({StorageBackend backend, Future<void> Function() cleanUp})>
    Function(int seed);

/// Runs seed [seed] on the backend [make] builds, and fails with the first
/// divergence from the model, or with unequal final dumps.
Future<void> runCompatSeed(
  String label,
  int seed,
  CompatBackendMaker make,
) async {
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
    expect(divergence, isNull, reason: '$label, seed $seed: $divergence');
  } finally {
    await store.dispose();
    await made.backend.dispose();
    await made.cleanUp();
  }
}

/// Registers one test per seed for [label], the backend [make] builds.
void registerCompatDriverTests(String label, CompatBackendMaker make) {
  group('compat driver on $label', () {
    for (var seed = 1; seed <= compatSeedCount; seed++) {
      test(
        'seed $seed: $compatOpCount ops agree with the model and the final dumps match',
        () => runCompatSeed(label, seed, make),
        timeout: t(60),
      );
    }
  });
}

/// A store that drops the metadata of every 50th write, silently: the red
/// sample that [compareToModel] must report.
final class _DroppingMetadataStore implements CompatStore {
  _DroppingMetadataStore(this._inner);

  final CompatStore _inner;
  int _writes = 0;

  bool _dropNow() => ++_writes % 50 == 0;

  @override
  Future<void> write(
    String key,
    Uint8List bytes, {
    String? contentType,
    Map<String, String> metadata = const {},
  }) => _inner.write(
    key,
    bytes,
    contentType: contentType,
    metadata: _dropNow() ? const {} : metadata,
  );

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

/// The tests every runner holds: the in-memory backend over every seed, the
/// pinned text of seed 1's first ops, and the red samples.
void registerCompatSharedTests() {
  registerCompatDriverTests(
    'InMemoryBackend',
    (seed) async => (backend: InMemoryBackend(), cleanUp: () async {}),
  );

  group('compat generator and checker', () {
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

    test('a store that drops the metadata of every 50th write is reported at '
        'the head that shows it', () async {
      // Write 50 drops the metadata of `b`; the head of `b` at index 50 is the
      // first op that can show it. Seed 1 is not used: it may overwrite the
      // key before any head or the final dump sees the loss.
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
