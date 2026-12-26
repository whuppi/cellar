import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart';
import 'package:cellar/src/rules/key_validation.dart' show stateKey;
import 'package:test/test.dart';

import '../harness/in_memory_backend.dart';
import '../harness/test_seal_ciphers.dart';
import '../harness/test_encryption.dart';

/// Opens a cellar over one store that stays between two calls, with these
/// buckets and this encryption, or none.
typedef OpenCellar = Future<Cellar> Function(
  Map<String, BucketConfig> buckets,
  CellarEncryption? encryption,
);

/// A platform's store, and a way to lose the record of an object in it, or null
/// where a body has no record of its own to lose.
typedef ClaimStore = ({
  OpenCellar open,
  Future<void> Function(String bucket, String key)? loseRecord,
});

const int _chunk = 4096;

Uint8List _bytes(int length) =>
    Uint8List.fromList([for (var i = 0; i < length; i++) i % 251]);

WrappingKey _key(String id, int seed) =>
    WrappingKey(id, Uint8List.fromList(List.filled(32, seed)));

CellarEncryption _under(WrappingKeys keys) =>
    CellarEncryption(cipher: testAes256Gcm, wrappingKeys: keys);

/// One wrapping key, and a call that runs one time when the layer asks for it to
/// seal: after a copy has read its source, and before it commits.
final class _KeysWithCall implements WrappingKeys {
  _KeysWithCall(this._wrappingKey);

  final WrappingKey _wrappingKey;

  Future<void> Function()? onSeal;

  @override
  Future<WrappingKey?> current(ObjectPlace place) async {
    final call = onSeal;
    onSeal = null;
    await call?.call();
    return _wrappingKey;
  }

  @override
  WrappingKey? withId(String id, ObjectPlace place) =>
      id == _wrappingKey.id ? _wrappingKey : null;
}

/// Passes a streamed body on and counts how much of it the layer above holds.
final class _MeteredBackend extends ForwardingBackend {
  _MeteredBackend(super.inner, this.meter);

  final _Meter meter;

  @override
  Future<void> writeStream(
    String key,
    Stream<List<int>> byteStream, [
    WriteOptions options = const WriteOptions(),
  ]) => super.writeStream(key, byteStream.map(meter.taken), options);

  @override
  Stream<List<int>> readStream(String key) async* {
    // Events of the size a file is read in, so that the count is the layer's.
    await for (final event in super.readStream(key)) {
      for (var at = 0; at < event.length; at += 1024) {
        final end = min(at + 1024, event.length);
        yield meter.given(Uint8List.sublistView(event as Uint8List, at, end));
      }
    }
  }
}

/// Runs [beforeCommit] one time, after the layer above has made its last check
/// and before the store commits: as a body ends, and as a record is replaced.
final class _LateWriter extends ForwardingBackend {
  _LateWriter(super.inner);

  Future<void> Function()? beforeCommit;

  Future<void> _writeNow() async {
    final write = beforeCommit;
    beforeCommit = null;
    await write?.call();
  }

  @override
  Future<void> writeStream(
    String key,
    Stream<List<int>> byteStream, [
    WriteOptions options = const WriteOptions(),
  ]) {
    Stream<List<int>> body() async* {
      yield* byteStream;
      await _writeNow();
    }

    return super.writeStream(key, body(), options);
  }

  @override
  Future<void> replaceMetadata(
    String key, {
    String? contentType,
    Map<String, String> metadata = const {},
    String? ifMatch,
  }) async {
    await _writeNow();
    return super.replaceMetadata(
      key,
      contentType: contentType,
      metadata: metadata,
      ifMatch: ifMatch,
    );
  }
}

/// The bytes given to the encryption layer and not yet taken from it.
final class _Meter {
  int _held = 0;
  int most = 0;

  List<int> given(List<int> event) {
    _held += event.length;
    most = max(most, _held);
    return event;
  }

  List<int> taken(List<int> event) {
    _held -= event.length;
    return event;
  }

  void reset() => most = _held = 0;
}

/// What the README and the seal format's list of what a sealed store does not
/// protect say of encryption, and no other battery holds. A test of the group
/// that names the README is one of its sentences; the others hold sentences of
/// `docs/ARCHITECTURE.md` and of the doc comment of `Cellar.copy`.
void runReadmeEncryptionClaimsBattery(
  String name,
  Future<ClaimStore> Function() create,
) {
  group('README, encryption over $name', () {
    test('each mode does what its row of the table says', () async {
      final made = await create();
      final cellar = await made.open({
        'main': const BucketConfig(),
        'by_default': const BucketConfig(
          encryptionMode: EncryptionMode.byDefault,
        ),
        'on_request': const BucketConfig(
          encryptionMode: EncryptionMode.onRequest,
        ),
        'none': const BucketConfig(encryptionMode: EncryptionMode.none),
      }, testEncryption());
      addTearDown(cellar.dispose);

      Future<bool> encrypts(String bucket, bool? asked) async {
        await cellar.write('k', _bytes(10), bucket: bucket, encrypt: asked);
        expect(await cellar.read('k', bucket: bucket), _bytes(10));
        return (await cellar.head('k', bucket: bucket))!.encrypted;
      }

      expect(await encrypts('main', null), isTrue);
      await expectLater(encrypts('main', false), throwsArgumentError);
      expect(await encrypts('by_default', null), isTrue);
      expect(await encrypts('by_default', false), isFalse);
      expect(await encrypts('on_request', null), isFalse);
      expect(await encrypts('on_request', true), isTrue);
      expect(await encrypts('none', null), isFalse);
      await expectLater(
        encrypts('none', true),
        throwsA(isA<CapabilityMissingError>()),
      );
    });

    test('a move and a copy give an object the current key, and an object that '
        'stays keeps its old one', () async {
      final made = await create();
      const buckets = {'main': BucketConfig()};
      final old = _key('2026', 1);
      final now = _key('2027', 2);
      final before = await made.open(buckets, _under(WrappingKeys.single(old)));
      for (final key in ['stay', 'move', 'copy', 'write']) {
        await before.write(key, _bytes(9000));
      }
      await before.dispose();

      final ring = await made.open(
        buckets,
        _under(WrappingKeys.ring(current: now, retired: [old])),
      );
      expect(await ring.read('stay'), _bytes(9000));
      await ring.move('move', 'moved');
      await ring.copy('copy', 'copied');
      await ring.write('write', _bytes(9000));
      await ring.replaceMetadata('stay', metadata: {'title': 'x'});
      await ring.dispose();

      final after = await made.open(buckets, _under(WrappingKeys.single(now)));
      addTearDown(after.dispose);
      for (final key in ['moved', 'copied', 'write']) {
        expect(await after.read(key), _bytes(9000), reason: key);
      }
      for (final key in ['stay', 'copy']) {
        await expectLater(
          after.read(key),
          throwsA(isA<EncryptionKeyMissingError>()),
          reason: key,
        );
      }
    });

    test('the loop for a changed key finds the objects of the old one, and a '
        'copy onto itself gives each the new one', () async {
      final made = await create();
      const buckets = {'main': BucketConfig()};
      final old = _key('2026', 1);
      final now = _key('2027', 2);
      final before = await made.open(buckets, _under(WrappingKeys.single(old)));
      final ids = <String, String>{};
      for (var i = 0; i < 5; i++) {
        await before.write('p/$i', _bytes(i * 3000), metadata: {'n': '$i'});
        ids['p/$i'] = (await before.head('p/$i'))!.seal!.id;
      }
      await before.dispose();

      final ring = await made.open(
        buckets,
        _under(WrappingKeys.ring(current: now, retired: [old])),
      );
      await ring.write('new', _bytes(10));
      Future<int> rewrap() async {
        var found = 0;
        await for (final object in ring.walk('', withInfo: true)) {
          if (object.info?.seal?.wrappingKeyId == '2026') {
            await ring.copy(object.key, object.key);
            found++;
          }
        }
        return found;
      }

      // A move onto the same key leaves the old key in place.
      await ring.move('p/0', 'p/0');
      expect((await ring.head('p/0'))!.seal!.wrappingKeyId, '2026');
      expect(await rewrap(), 5);
      expect(await rewrap(), 0);
      await ring.dispose();

      final after = await made.open(buckets, _under(WrappingKeys.single(now)));
      addTearDown(after.dispose);
      for (var i = 0; i < 5; i++) {
        expect(await after.read('p/$i'), _bytes(i * 3000));
        final info = (await after.head('p/$i'))!;
        expect(info.metadata, {'n': '$i'});
        expect(info.seal!.id, ids['p/$i'], reason: 'the content is the same');
      }
      await after.write('p/1', _bytes(3000));
      expect((await after.head('p/1'))!.seal!.id, isNot(ids['p/1']));
    });

    test('a copy onto its own key never puts an older version over a write of '
        'another instance', () async {
      final made = await create();
      const buckets = {'main': BucketConfig()};
      final keys = _KeysWithCall(_key('k', 1));
      final one = await made.open(buckets, _under(keys));
      addTearDown(one.dispose);
      final other = await made.open(
        buckets,
        _under(WrappingKeys.single(_key('k', 1))),
      );
      addTearDown(other.dispose);

      await one.write('a', _bytes(9000));
      keys.onSeal = () => other.write('a', _bytes(7));
      await one.copy('a', 'a');
      expect(keys.onSeal, isNull, reason: 'the other write ran');
      expect(await other.read('a'), _bytes(7));
      expect(await one.read('a'), _bytes(7));
    });
  });

  group('encryption over $name', () {
    test('a copy onto its own key changes the record alone', () async {
      final made = await create();
      final cellar = await made.open(const {
        'main': BucketConfig(),
      }, _under(WrappingKeys.single(_key('k', 1))));
      addTearDown(cellar.dispose);

      await cellar.write('a', _bytes(9000));
      final before = (await cellar.head('a'))!;
      await cellar.copy('a', 'a');
      final after = (await cellar.head('a'))!;
      expect(after.etag, before.etag);
      expect(after.lastModified, before.lastModified);
      expect(after.agedFrom, before.agedFrom);
      expect(await cellar.read('a'), _bytes(9000));
    });

    test(
      'an encrypted object whose record is lost reads as its encrypted bytes '
      'in a byDefault bucket, and is refused in a required one',
      () async {
        final made = await create();
        final loseRecord = made.loseRecord;
        if (loseRecord == null) {
          markTestSkipped('the body and its record are one row here');
          return;
        }
        Future<Cellar> as(EncryptionMode mode) => made.open({
          'main': BucketConfig(encryptionMode: mode),
        }, testEncryption());

        final first = await as(EncryptionMode.required);
        await first.write('a', _bytes(5000));
        await first.dispose();
        await loseRecord('main', 'a');

        final mixed = await as(EncryptionMode.byDefault);
        final seen = await mixed.read('a');
        expect(seen, hasLength(5000 + 16 * 3));
        expect(seen.sublist(0, 5000), isNot(_bytes(5000)));
        expect((await mixed.head('a'))!.encrypted, isFalse);
        await mixed.dispose();

        final strict = await as(EncryptionMode.required);
        addTearDown(strict.dispose);
        await expectLater(
          strict.read('a'),
          throwsA(isA<UnencryptedObjectError>()),
        );
      },
    );
  });
}

/// The guide's loop: gives every object the format of this version, and answers
/// the keys that cannot have it where they are.
Future<List<String>> _sealEverything(Cellar cellar) async {
  final blocked = <String>[];
  await for (final object in cellar.walk('', withInfo: true)) {
    final info = object.info;
    if (info == null || info.seal != null) continue;
    try {
      if (info.encrypted) {
        await cellar.copy(info.key, info.key);
      } else {
        await cellar.writeStream(
          info.key,
          cellar.readStream(info.key),
          contentType: info.contentType,
          metadata: info.metadata,
          ifMatch: info.etag,
        );
      }
    } on KeyConflictError {
      blocked.add(info.key);
    }
  }
  return blocked;
}

/// The tests that need no platform: what the layer holds in memory, what a
/// state record shows, and a record without its seal entry.
void runReadmeEncryptionLayerClaims() {
  test('README: a stream holds about one chunk, not the object', () async {
    final meter = _Meter();
    final layer = encryptedOver(
      _MeteredBackend(InMemoryBackend(), meter),
      encryption: testEncryption(chunkSize: _chunk),
    );
    const length = 100 * _chunk + 7;
    // One chunk, its tag, the end mark and the event under way.
    const bound = _chunk + 16 + 16 + 1024;

    Stream<List<int>> source() async* {
      final body = _bytes(length);
      for (var at = 0; at < length; at += 1024) {
        yield meter.given(
          Uint8List.sublistView(body, at, min(at + 1024, length)),
        );
      }
    }

    await layer.writeStream('a', source());
    expect(meter.most, inInclusiveRange(_chunk, bound));

    meter.reset();
    var read = 0;
    await for (final event in layer.readStream('a')) {
      meter.taken(event);
      read += event.length;
      // A tag of 16 bytes goes with every chunk and never comes out.
      meter.taken(Uint8List(16));
      await Future<void>.value();
    }
    expect(read, length);
    expect(meter.most, inInclusiveRange(_chunk, bound + _chunk));
  });

  group('the state record of an encrypted bucket', () {
    Future<Map<String, Object?>> recordOf(Lifecycle lifecycle) async {
      final store = InMemoryBackend();
      final cellar = Cellar.withBackends(
        {'main': store},
        defaultBucket: 'main',
        lifecycles: {'main': lifecycle},
        encryption: testEncryption(),
      );
      await cellar.open();
      for (var i = 0; i < 3; i++) {
        await cellar.write('secret/$i', _bytes(100));
      }
      await cellar.runLifecycle();
      await cellar.read('secret/1');
      await cellar.dispose();
      final record = jsonDecode(utf8.decode(await store.read(stateKey))) as Map;
      await store.dispose();
      return record.cast();
    }

    test('shows the size, the number of objects and the time of the last work, '
        'with no key', () async {
      final record = await recordOf(const Lifecycle(maxAge: Duration(days: 1)));
      expect(record['estimate'], 3 * (100 + 16 * 2));
      expect(record['objects'], 3);
      expect(record['lastPassAt'], isA<int>());
      expect(record['bits'], 0, reason: 'oldestFirst keeps no marks');
      expect('$record', isNot(contains('secret')));
    });

    test('has marks of what was read in an unreadFirst bucket', () async {
      final record = await recordOf(
        const Lifecycle(maxBytes: 100000, order: EvictionOrder.unreadFirst),
      );
      expect(record['bits'], greaterThan(0));
      final marks = base64Decode(record['current']! as String);
      expect(marks.any((byte) => byte != 0), isTrue);
    });
  });

  test('a copy of an object onto itself never puts an older version over a '
      'write of another instance', () async {
    for (final old in [false, true]) {
      final store = InMemoryBackend();
      if (old) await plantEncryptorFormat(store, 'a', _bytes(300));
      final encryption = testEncryption(encryptorFormat: testEncryptorFormat());
      final late = _LateWriter(store);
      final one = encryptedOver(late, encryption: encryption);
      final other = encryptedOver(store, encryption: encryption);
      if (!old) await one.write('a', _bytes(300));
      late.beforeCommit = () => other.write('a', _bytes(7));
      await one.copy('a', 'a');
      expect(late.beforeCommit, isNull, reason: 'the other write ran');
      expect(await other.read('a'), _bytes(7), reason: 'of 1.0.0: $old');
    }
  });

  test('the guide seals what 1.0.0 and a plain time left, and then finds '
      'nothing that needs the old reader', () async {
    final store = InMemoryBackend();
    await plantEncryptorFormat(store, 'old', _bytes(300));
    await store.write(
      'plain',
      _bytes(300),
      const WriteOptions(contentType: 'a/b', metadata: {'title': 'x'}),
    );
    final cellar = Cellar.withBackends(
      {'main': store},
      defaultBucket: 'main',
      encryption: testEncryption(encryptorFormat: testEncryptorFormat()),
      encryptionModes: const {'main': EncryptionMode.byDefault},
    );
    await cellar.open();
    await cellar.write('new', _bytes(300));

    Future<int> left() async {
      var left = 0;
      await for (final object in cellar.walk('', withInfo: true)) {
        final info = object.info;
        if (info == null || !info.encrypted || info.seal == null) left++;
      }
      return left;
    }

    expect(await left(), 2);
    final old = (await cellar.head('old'))!;
    expect((old.encrypted, old.seal), (true, null));
    await cellar.replaceMetadata('old', metadata: {'title': 'y'});
    expect((await cellar.head('old'))!.seal, isNull);
    expect(await _sealEverything(cellar), isEmpty);
    expect(await left(), 0);
    await cellar.dispose();

    final strict = Cellar.withBackends(
      {'main': store},
      defaultBucket: 'main',
      encryption: testEncryption(),
    );
    addTearDown(strict.dispose);
    await strict.open();
    for (final key in ['old', 'plain', 'new']) {
      expect(await strict.read(key), _bytes(300), reason: key);
    }
    final plain = (await strict.head('plain'))!;
    expect((plain.contentType, plain.metadata['title']), ('a/b', 'x'));
  });

  test('the guide names the keys that a chunked store of 1.0.0 cannot convert, '
      'and converts them when one of the two has moved', () async {
    final encryptorFormat = testEncryptorFormat();
    final old = InMemoryBackend();
    for (final key in ['a', 'a/c', 'b']) {
      final body = await encryptorFormat.encryptor.encryptBytes(
        _bytes(300),
        'encryptorFormat',
      );
      await old.write('${key}__g0__c0', body);
      await old.write(
        '${key}__manifest',
        Uint8List(0),
        WriteOptions(
          metadata: {
            'encrypted': 'true',
            'originalSize': '300',
            'generation': '0',
            'chunkCount': '1',
            'totalSize': '${body.length}',
          },
        ),
      );
    }
    final cellar = Cellar.withBackends(
      {'main': ChunkedBackendUpgrade(oldStore: old, current: old)},
      defaultBucket: 'main',
      encryption: testEncryption(encryptorFormat: encryptorFormat),
    );
    addTearDown(cellar.dispose);
    await cellar.open();

    expect(await _sealEverything(cellar), unorderedEquals(['a', 'a/c']));
    expect((await cellar.head('b'))!.seal, isNotNull);
    expect(await cellar.read('a'), _bytes(300));
    expect(await cellar.read('a/c'), _bytes(300));

    await cellar.move('a/c', 'c');
    expect(await _sealEverything(cellar), isEmpty);
    for (final key in ['a', 'b', 'c']) {
      expect(await cellar.read(key), _bytes(300), reason: key);
      expect((await cellar.head(key))!.seal, isNotNull, reason: key);
    }
  });

  test('a record without its seal entry is an unencrypted object of the '
      'encrypted bytes, outside a required bucket', () async {
    final store = InMemoryBackend();
    await encryptedOver(store)
        .write('a', _bytes(5000), const WriteOptions(metadata: {'title': 'x'}));
    final body = await store.read('a');
    await store.replaceMetadata('a', metadata: {'title': 'x'});
    expect(await encryptedOver(store).read('a'), body);
    await expectLater(
      encryptedOver(store, mode: EncryptionMode.required).read('a'),
      throwsA(isA<UnencryptedObjectError>()),
    );
  });
}
