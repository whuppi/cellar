/// The README's samples that run, called as the page shows them.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart';
import 'package:cellar/testing.dart' show memoryCellar;
import 'package:test/test.dart';

import '../conformance/broken_backends.dart';
import '../doc_samples/run/conformance.dart' as conformance;
import '../doc_samples/run/profile_keys.dart';
import '../doc_samples/run/readme.dart' as readme;
import '../harness/bytes_by.dart';
import '../harness/in_memory_backend.dart';
import '../harness/test_encryption.dart';
import '../harness/test_seal_ciphers.dart';
import '../harness/timeouts.dart';

final WrappingKey _oldKey = WrappingKey(
  '2026',
  Uint8List.fromList(List.filled(32, 1)),
);
final WrappingKey _newKey = WrappingKey(
  '2027',
  Uint8List.fromList(List.filled(32, 2)),
);

Uint8List _bytes(int length, int seed) =>
    bytesBy(length, (i) => (i + seed) % 251);

Future<Cellar> _open(InMemoryBackend store, WrappingKeys keys) async {
  final cellar = Cellar.withBackends(
    {'library': store},
    defaultBucket: 'library',
    encryption: testEncryption(cipher: testAes256Gcm, wrappingKeys: keys),
  );
  await cellar.open();
  addTearDown(cellar.dispose);
  return cellar;
}

Uint8List _text(String text) => Uint8List.fromList(utf8.encode(text));

/// A cellar over memory with the buckets that the page's samples name.
Future<Cellar> _library({CellarEncryption? encryption}) async {
  final cellar = memoryCellar(
    buckets: const {
      'library': BucketConfig(),
      'image_cache': BucketConfig(),
      'downloading': BucketConfig(),
    },
    defaultBucket: 'library',
    encryption: encryption,
  );
  await cellar.open();
  addTearDown(cellar.dispose);
  return cellar;
}

Future<Cellar> _over(StorageBackend store) async {
  final cellar = Cellar.withBackends({
    'library': store,
  }, defaultBucket: 'library');
  await cellar.open();
  addTearDown(cellar.dispose);
  return cellar;
}

/// Runs [act] and answers the lines it printed.
Future<List<String>> _printed(Future<void> Function() act) async {
  final lines = <String>[];
  await runZoned(
    act,
    zoneSpecification: ZoneSpecification(
      print: (self, parent, zone, line) => lines.add(line),
    ),
  );
  return lines;
}

final Random _random = Random.secure();

/// 128 random bits as text.
String _randomId() => [
  for (var i = 0; i < 16; i++)
    _random.nextInt(256).toRadixString(16).padLeft(2, '0'),
].join();

/// Takes what a sample plays.
final class _Player implements Sink<List<int>> {
  final BytesBuilder played = BytesBuilder();

  @override
  void add(List<int> data) => played.add(data);

  @override
  void close() {}
}

/// Another writer, or a failure, that comes one time: just before the write of
/// [key] reaches the store.
final class _BeforeWrite extends ForwardingBackend {
  _BeforeWrite(super.inner, this.key, this.act);

  final String key;
  Future<void> Function()? act;

  Future<void> _reached(String written) async {
    final now = act;
    if (written != key || now == null) return;
    act = null;
    await now();
  }

  @override
  Future<void> write(
    String key,
    Uint8List bytes, [
    WriteOptions options = const WriteOptions(),
  ]) async {
    await _reached(key);
    return super.write(key, bytes, options);
  }

  @override
  Future<void> writeStream(
    String key,
    Stream<List<int>> byteStream, [
    WriteOptions options = const WriteOptions(),
  ]) async {
    await _reached(key);
    return super.writeStream(key, byteStream, options);
  }
}

/// A store that a browser may delete, until the app asks for the grant.
final class _Grant implements PersistencePermission {
  _Grant(this.now);

  StoragePersistence now;
  int asked = 0;

  @override
  Future<StoragePersistence> state() async => now;

  @override
  Future<StoragePersistence> request() async {
    asked++;
    return now = StoragePersistence.persistent;
  }
}

final class _GrantedBackend extends ForwardingBackend {
  _GrantedBackend(this.grant) : super(InMemoryBackend());

  final _Grant grant;

  @override
  BackendCapabilities get capabilities => _capabilities;

  late final BackendCapabilities _capabilities = BackendCapabilities(
    volumes: null,
    mover: null,
    storedBytes: null,
    conditions: inner.capabilities.conditions,
    encryption: false,
    otherWriters: null,
    verifier: null,
    materializer: null,
    persistence: grant,
    leftovers: null,
    ageStamps: null,
    clearer: null,
    keyLocks: null,
    storeAccess: null,
  );
}

/// Runs the samples of `test/doc_samples/run/` that take an open cellar.
void runReadmeSamplesBattery() {
  _runKeyChange();
  _runConditions();
  _runCalls();
  _runEncrypted();
  _runConformance();
}

void _runKeyChange() {
  group('README: the loop that changes the wrapping key', () {
    // No byte, less than a chunk, and several chunks.
    final bodies = {
      'episodes/one-piece/s01e03': _bytes(9000, 3),
      'posters/one-piece': _bytes(100, 5),
      'watchlist': Uint8List(0),
    };

    late InMemoryBackend store;

    setUp(() async {
      store = InMemoryBackend();
      final before = await _open(store, WrappingKeys.single(_oldKey));
      for (final MapEntry(:key, value: body) in bodies.entries) {
        await before.write(
          key,
          body,
          contentType: 'video/mp4',
          metadata: {'title': key},
        );
      }
    });

    Future<Cellar> openWithBoth() =>
        _open(store, WrappingKeys.ring(current: _newKey, retired: [_oldKey]));

    test('after it the new key alone reads every object, unchanged', () async {
      final cellar = await openWithBoth();
      await cellar.write('new', _bytes(10, 7));
      final newEtag = (await cellar.head('new'))!.etag;
      for (final key in bodies.keys) {
        expect((await cellar.head(key))!.seal!.wrappingKeyId, '2026');
      }

      expect(await readme.keyChange(cellar), isEmpty);

      final after = await _open(store, WrappingKeys.single(_newKey));
      expect(
        await after.listKeys(''),
        unorderedEquals([...bodies.keys, 'new']),
      );
      for (final MapEntry(:key, value: body) in bodies.entries) {
        final info = (await after.head(key))!;
        expect(info.seal!.wrappingKeyId, '2027', reason: key);
        expect(info.contentType, 'video/mp4');
        expect(info.metadata, {'title': key});
        expect(await after.read(key), body, reason: key);
      }
      expect((await after.head('new'))!.etag, newEtag);
    });

    test('it names an object whose record cellar cannot read, and changes the '
        'others', () async {
      store.damageObject('posters/one-piece');
      final cellar = await openWithBoth();

      expect(await readme.keyChange(cellar), ['posters/one-piece']);

      for (final key in ['episodes/one-piece/s01e03', 'watchlist']) {
        expect((await cellar.head(key))!.seal!.wrappingKeyId, '2027');
      }
    });
  });
}

final Matcher _refused = throwsA(isA<PreconditionFailedError>());

void _runConditions() {
  group('README: write only if nobody else did', () {
    test('the position is saved, unless another window saved one', () async {
      const key = 'continue-watching/planet-earth';
      final store = InMemoryBackend();
      final late = _BeforeWrite(store, key, null);
      final cellar = await _over(late);
      await cellar.write(key, _text('10'));
      await readme.ifMatch(cellar, _text('20'));
      expect(await cellar.read(key), _text('20'));

      late.act = () => store.write(key, _text('35'));
      await expectLater(readme.ifMatch(cellar, _text('30')), _refused);
      expect(await cellar.read(key), _text('35'));
    });

    test('the first watchlist wins', () async {
      final cellar = await _library();
      await readme.ifAbsent(cellar, _text('first'));
      await expectLater(readme.ifAbsent(cellar, _text('second')), _refused);
      expect(await cellar.read('watchlist'), _text('first'));
    });

    test('the counter counts every play, also beside another writer', () async {
      const key = 'rewatches/spirited-away';
      final store = InMemoryBackend();
      final late = _BeforeWrite(store, key, null);
      final cellar = await _over(late);

      // The other writer makes the first object, then replaces it.
      late.act = () => store.write(key, _text('5'));
      await readme.countPlay(cellar);
      expect(await cellar.read(key), _text('6'));
      late.act = () => store.write(key, _text('7'));
      await readme.countPlay(cellar);
      expect(await cellar.read(key), _text('8'));
      await readme.countPlay(cellar);
      expect(await cellar.read(key), _text('9'));
    });

    test('the small object names one whole set, also when another writer '
        'changed it first', () async {
      final store = InMemoryBackend();
      final late = _BeforeWrite(store, 'shelf/current', null);
      final cellar = await _over(late);
      Future<void> change(String name) => readme.changeSet(
        cellar,
        _text('$name episode'),
        _text('$name subtitles'),
        _text('$name thumbnail'),
        _randomId,
      );
      Future<List<String>> shelf() async {
        final set = utf8.decode(await cellar.read('shelf/current'));
        return [
          for (final part in ['episode', 'subtitles', 'thumbnail'])
            utf8.decode(await cellar.read('$set/$part')),
        ];
      }

      await change('one');
      expect(await shelf(), ['one episode', 'one subtitles', 'one thumbnail']);

      // A set of another writer reaches the shelf first, over nothing and over
      // an old set.
      for (final part in ['episode', 'subtitles', 'thumbnail']) {
        await store.write('shelf/other/$part', _text('other $part'));
      }
      Future<void> other() =>
          store.write('shelf/current', _text('shelf/other'));
      late.act = other;
      await expectLater(change('two'), _refused);
      expect(await shelf(), [
        'other episode',
        'other subtitles',
        'other thumbnail',
      ]);
      await store.delete('shelf/current');
      late.act = other;
      await expectLater(change('three'), _refused);
      expect((await shelf()).first, 'other episode');
    });

    test('two writers that start together leave the whole set of the one that '
        'won', () async {
      for (var round = 0; round < 50; round++) {
        final cellar = await _over(InMemoryBackend());
        Future<String?> change(String name) async {
          final part = _text(name);
          try {
            await readme.changeSet(cellar, part, part, part, _randomId);
            return name;
          } on PreconditionFailedError {
            return null;
          }
        }

        final done = await Future.wait([change('one'), change('two')]);
        final set = utf8.decode(await cellar.read('shelf/current'));
        final shown = [
          for (final part in ['episode', 'subtitles', 'thumbnail'])
            utf8.decode(await cellar.read('$set/$part')),
        ];
        final winner = done.nonNulls.single;
        expect(shown, [winner, winner, winner], reason: 'round $round');
      }
    });
  });
}

void _runCalls() {
  group('README: the calls of the usage chapter', () {
    test('write', () async {
      final cellar = await _library();
      final bar = <int>[];
      await readme.write(
        cellar,
        _text('hello'),
        Stream.fromIterable([_bytes(300, 1), _bytes(200, 2)]),
        bar.add,
      );

      const subtitles = 'subtitles/one-piece/s01e03.en';
      final info = (await cellar.head(subtitles))!;
      expect(info.contentType, 'text/vtt');
      expect(info.metadata, {'lang': 'en', 'checkedBy': 'pip'});
      expect(await cellar.read(subtitles), _text('hello'));
      expect(await cellar.read('episodes/one-piece/s01e03'), [
        ..._bytes(300, 1),
        ..._bytes(200, 2),
      ]);
      expect(bar.last, 500);
    });

    test('read', () async {
      final cellar = await _library();
      final episode = _bytes(60000, 4);
      await cellar.write('subtitles/one-piece/s01e03.en', _text('hello'));
      await cellar.write('episodes/one-piece/s01e03', episode);

      final player = _Player();
      final (subtitles, slice) = await readme.read(cellar, player);
      expect(subtitles, _text('hello'));
      expect(player.played.takeBytes(), episode);
      expect(slice, episode.sublist(44100, 44100 + 8192));
    });

    test('find and list', () async {
      final cellar = await _library();
      for (final key in ['posters/spirited-away', 'posters/one-piece']) {
        await cellar.write(
          key,
          _bytes(10, 1),
          contentType: 'image/jpeg',
          metadata: {'from': 'dad'},
        );
      }
      await cellar.write('episodes/one-piece/s01e03', _bytes(20, 1));

      var posters = <ObjectInfo>[];
      final lines = await _printed(() async {
        posters = await readme.findAndList(cellar);
      });
      expect(posters.map((info) => info.key), [
        'posters/one-piece',
        'posters/spirited-away',
      ]);
      expect(lines, [
        '10 bytes, image/jpeg, {from: dad}',
        'episodes/one-piece/s01e03: 20 bytes',
      ]);
    });

    test('delete', () async {
      final cellar = await _library();
      await cellar.write('episodes/planet-earth/s01e03', _bytes(1, 1));
      await cellar.write('episodes/planet-earth/s01e04', _bytes(1, 1));
      await cellar.write('episodes/one-piece/s01e03', _bytes(1, 1));
      await cellar.write('a', _bytes(1, 1), bucket: 'image_cache');

      await readme.delete(cellar);
      expect(await cellar.listKeys(''), ['episodes/one-piece/s01e03']);
      expect(await cellar.listKeys('', bucket: 'image_cache'), isEmpty);
    });

    test('copy and move, and the last line never replaces an object', () async {
      final cellar = await _library();
      const episode = 'episodes/re-zero/s03e07';
      Future<void> fill(String list) async {
        await cellar.write('watchlist', _text(list));
        await cellar.write('posters/untitled', _text('poster'));
        await cellar.write(episode, _text('episode'), bucket: 'downloading');
        await cellar.write('episodes/new/a', _text('a'));
      }

      await fill('list');
      await readme.copyAndMove(cellar);
      expect(await cellar.listKeys(''), [
        'episodes/re-zero/s03e07',
        'episodes/seen/a',
        'posters/re-zero',
        'watchlist',
        'watchlist_2026',
        'watchlist_backup',
      ]);
      expect(await cellar.listKeys('', bucket: 'downloading'), isEmpty);
      expect(await cellar.read('watchlist_backup'), _text('list'));
      expect(await cellar.read(episode), _text('episode'));

      await fill('longer list');
      await expectLater(readme.copyAndMove(cellar), _refused);
      expect(await cellar.read('watchlist_backup'), _text('longer list'));
      expect(await cellar.read('watchlist_2026'), _text('list'));
    });

    test('changes: the shelf is shown again for its episode alone', () async {
      final cellar = await _library();
      var shown = 0;
      final listening = readme.changes(cellar, () async => shown++);
      const episode = 'episodes/re-zero/s03e07';
      await cellar.write('watchlist', _text('list'));
      await cellar.write(episode, _text('a'), bucket: 'downloading');
      await cellar.write(episode, _text('a'));
      await cellar.deletePrefix('episodes/');
      await cellar.dispose();
      await listening;
      expect(shown, 2);
    });

    test(
      'persistence: the app asks only where the browser may delete',
      () async {
        for (final (now, asked) in [
          (StoragePersistence.bestEffort, 1),
          (StoragePersistence.persistent, 0),
          (StoragePersistence.unknown, 0),
        ]) {
          final grant = _Grant(now);
          await readme.persistence(await _over(_GrantedBackend(grant)));
          expect(grant.asked, asked, reason: '$now');
        }
      },
    );

    test('errors: a full store is silent, another failure and a missing key '
        'are printed', () async {
      const key = 'posters/spirited-away';
      const missing = 'no object at posters/spirited-away';
      for (final (error, lines) in [
        (null, <String>[]),
        (const StorageFullError(key), [missing]),
        (const WriteError(key), ['storage failed: Write failed', missing]),
      ]) {
        final store = _BeforeWrite(
          InMemoryBackend(),
          key,
          error == null ? null : () async => throw error,
        );
        final cellar = await _over(store);
        expect(
          await _printed(() => readme.errors(cellar, _bytes(3, 1))),
          lines,
          reason: '$error',
        );
      }
    });
  });
}

void _runEncrypted() {
  group('README: encrypted objects', () {
    test('an episode goes in and out as a stream, and half of it as a '
        'range', () async {
      final cellar = await _library(encryption: testEncryption());
      final episode = _bytes(20000, 6);
      final player = _Player();
      final part = await readme.streamEncrypted(
        cellar,
        Stream.value(episode),
        player,
      );
      expect(player.played.takeBytes(), episode);
      expect(part, episode.sublist(10000, 11000));
    });

    test('a download is stored in parts, each readable at once', () async {
      final cellar = await _library(encryption: testEncryption());
      Stream<Uint8List> download() async* {
        for (var i = 0; i < 3; i++) {
          yield _bytes(100, i);
          // The loop asks for the next part once this one is stored.
          expect(
            await cellar.read('parts/planet-earth/s01e03/$i'),
            _bytes(100, i),
          );
        }
      }

      await readme.playWhileDownloading(cellar, download());
      expect(await cellar.listKeys('parts/'), hasLength(3));
    });

    test('each profile has its own wrapping key', () async {
      final unlocked = {'dad': _oldKey, 'pip': _newKey};
      final store = InMemoryBackend();
      final keys = ProfileKeys(unlocked);
      Cellar profile(String name) => Cellar.withBackends(
        {'library': store},
        defaultBucket: 'library',
        keyPrefix: 'profile/$name',
        encryption: testEncryption(wrappingKeys: keys),
      );
      const episode = 'episodes/planet-earth/s01e03';
      final dad = profile('dad');
      final pip = profile('pip');
      for (final (cellar, id) in [(dad, '2026'), (pip, '2027')]) {
        await cellar.open();
        addTearDown(cellar.dispose);
        await cellar.write(episode, _text(id));
        expect((await cellar.head(episode))!.seal!.wrappingKeyId, id);
        expect(await cellar.read(episode), _text(id));
      }

      unlocked.remove('dad');
      final locked = throwsA(isA<EncryptionKeyMissingError>());
      await expectLater(dad.read(episode), locked);
      await expectLater(dad.write(episode, _text('x')), locked);
      expect(await pip.read(episode), _text('2027'));

      // Pip's key under the id that dad's record names does not answer.
      const place = ObjectPlace(bucket: 'library', key: 'profile/pip/$episode');
      expect(keys.withId('2026', place), isNull);
      expect(keys.withId('2027', place), same(_newKey));
    });
  });
}

void _runConformance() {
  group('README: the tests for a backend of your own', () {
    final whole = conformance.MyBackend.store;
    tearDown(() => conformance.MyBackend.store = whole);

    test('pass a backend that keeps the contract', () async {
      await conformance.main();
    }, timeout: t(60));

    test('fail one that changes a byte', () async {
      conformance.MyBackend.store = () =>
          BrokenBackend(InMemoryBackend(), Fault.flipsBytes);
      await expectLater(conformance.main(), throwsStateError);
    }, timeout: t(60));
  });
}

/// Runs the samples that build their own cellar, over [name]: the folders of
/// [makeRoots], which a browser does not use, empty at the start of each test.
void runReadmeOwnCellarBattery(
  String name,
  Future<StorageRoots> Function() makeRoots,
) {
  group('README, a cellar of its own over $name', () {
    late StorageRoots roots;

    setUp(() async => roots = await makeRoots());

    Future<Cellar> opened(Cellar cellar) async {
      addTearDown(cellar.dispose);
      await cellar.open();
      return cellar;
    }

    test('buckets', () async {
      final cellar = await readme.buckets(roots, _text('sub'), _text('poster'));
      addTearDown(cellar.dispose);
      expect(await cellar.listKeys('', bucket: 'library'), [
        'subtitles/one-piece/s01e03.en',
      ]);
      expect(await cellar.listKeys('', bucket: 'image_cache'), [
        'posters/one-piece',
      ]);
      await cellar.write('half', _text('x'), bucket: 'downloading');
      await cellar.dispose();

      final again = await readme.buckets(roots, _text('sub'), _text('poster'));
      addTearDown(again.dispose);
      expect(await again.exists('half', bucket: 'downloading'), isFalse);
    });

    test('one prefix per user', () async {
      final mine = await readme.keyPrefix(roots, _text('list'));
      expect(mine.map((info) => info.key), ['watchlist']);
      final all = await opened(Cellar(name: 'jellyflix', roots: roots));
      expect(await all.listKeys(''), ['profile/dad/watchlist']);
    });

    test('limits', () async {
      final buckets = readme.limits();
      expect(buckets['image_cache']!.lifecycle!.maxBytes, 100 * 1024 * 1024);
      expect(buckets['downloads']!.lifecycle!.maxAge, const Duration(days: 30));
      Cellar build() => Cellar(
        name: 'jellyflix',
        roots: roots,
        buckets: buckets,
        defaultBucket: 'downloads',
      );
      final cellar = await opened(build());
      for (final bucket in buckets.keys) {
        await cellar.write('a', _text('a'), bucket: bucket);
      }
      await cellar.dispose();
      final again = await opened(build());
      expect(await again.exists('a', bucket: 'image_cache'), isTrue);
      expect(await again.exists('a', bucket: 'downloads'), isTrue);
      expect(await again.exists('a', bucket: 'downloading'), isFalse);
    });

    test('a clock of your own', () async {
      var asked = 0;
      final cellar = await opened(
        readme.trustedNow(roots, () async {
          asked++;
          return DateTime.utc(2027);
        }),
      );
      await cellar.write('a', _text('abc'));
      expect(await cellar.storedBytes(), 3);
      expect(asked, isPositive);
    });

    test('checksum', () async {
      const key = 'episodes/planet-earth/s01e03';
      for (final (checksum, outcome) in [
        (false, VerifyOutcome.noChecksum),
        (true, VerifyOutcome.verified),
      ]) {
        final cellar = await opened(
          Cellar(
            name: 'jellyflix',
            roots: roots,
            buckets: {'default': BucketConfig(checksum: checksum)},
          ),
        );
        await cellar.write(key, _bytes(100, 1));
        await cellar.dispose();
        expect(await readme.checksum(roots), outcome);
      }
    });

    test('which buckets are encrypted', () async {
      final cellar = await opened(
        readme.encryptionModes(roots, testEncryption()),
      );
      await cellar.write('a', _text('a'));
      await cellar.write('a', _text('a'), bucket: 'image_cache');
      expect((await cellar.head('a'))!.encrypted, isTrue);
      expect(
        (await cellar.head('a', bucket: 'image_cache'))!.encrypted,
        isFalse,
      );
    });

    test('the new wrapping key and the old one', () async {
      final before = await opened(
        Cellar(
          name: 'jellyflix',
          roots: roots,
          encryption: testEncryption(
            wrappingKeys: WrappingKeys.single(_oldKey),
          ),
        ),
      );
      await before.write('old', _text('old'));
      await before.dispose();

      final cellar = await opened(
        readme.wrappingKeyRing(
          roots,
          testAes256Gcm,
          Uint8List.fromList(List.filled(32, 2)),
          Uint8List.fromList(List.filled(32, 1)),
        ),
      );
      expect(await cellar.read('old'), _text('old'));
      await cellar.write('new', _text('new'));
      expect((await cellar.head('new'))!.seal!.wrappingKeyId, '2027');
    });
  });
}
