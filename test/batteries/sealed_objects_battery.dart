/// Sealed objects over a store: every refusal of the format's section on
/// reading, what each call reads, and what a change of the object under a read
/// gives. Platform-blind: runs on the store it is given.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/src/decorators/encrypted/sealed/seal_frame.dart';
import 'package:cellar/src/decorators/encrypted/sealed/seal_grant.dart';
import 'package:cellar/src/decorators/encrypted/store/seal_sessions.dart';
import 'package:cellar/src/decorators/encrypted/store/sealed_objects.dart';
import 'package:cellar/src/foundation/event_loop/event_loop.dart';
import 'package:cellar/src/rules/reserved_metadata.dart';
import 'package:test/test.dart';

import '../harness/test_seal_ciphers.dart';
import '../harness/timeouts.dart';
import '../vectors/seal_1.dart';

/// A store under test, and how to release it.
typedef SealedStore = ({StorageBackend store, Future<void> Function() close});

typedef _Json = Map<String, Object?>;

final _Json _refusals = jsonDecode(sealRefusalsJson) as _Json;

final Uint8List _vectorKey = Uint8List.fromList([
  for (var i = 0; i < 32; i++) 0x40 + i,
]);

Uint8List _plaintext(int length) =>
    Uint8List.fromList([for (var i = 0; i < length; i++) i % 251]);

/// Where [got] first differs from [want], or null when they are the same bytes.
/// The matcher of two lists takes over a second for sixteen million bytes.
String? _firstDifference(Uint8List got, Uint8List want) {
  if (got.length != want.length) {
    return '${got.length} bytes, not ${want.length}';
  }
  for (var i = 0; i < got.length; i++) {
    if (got[i] != want[i]) return 'byte $i is ${got[i]}, not ${want[i]}';
  }
  return null;
}

/// The application's keys: a map a test changes, and the ids it was asked for.
final class _Keys implements WrappingKeys {
  WrappingKey? now = WrappingKey('k1', _vectorKey);
  late Map<String, WrappingKey> byId = {'k1': now!};
  final List<String> asked = [];

  @override
  WrappingKey? current(ObjectPlace place) => now;

  @override
  WrappingKey? withId(String id, ObjectPlace place) {
    asked.add(id);
    return byId[id];
  }
}

/// Counts what the layer asks of the store, and can act before a body read.
final class _Watched extends ForwardingBackend {
  _Watched(super.inner);

  final List<String> calls = [];

  /// Runs once, before the next read of a body.
  Future<void> Function()? beforeBody;

  Future<void> _act() async {
    final act = beforeBody;
    beforeBody = null;
    await act?.call();
  }

  @override
  Future<ObjectInfo?> head(String key) {
    calls.add('head');
    return super.head(key);
  }

  @override
  Future<Uint8List> readRange(
    String key, {
    required int start,
    required int length,
  }) async {
    calls.add('range $start+$length');
    await _act();
    return super.readRange(key, start: start, length: length);
  }

  @override
  Stream<List<int>> readStream(String key) async* {
    calls.add('stream');
    await _act();
    yield* super.readStream(key);
  }
}

/// 2^40, no shift: one works on 32 bits once compiled to JavaScript.
const int _pow2of40 = 1099511627776;

/// A store that says every body is [_size] bytes long, and answers zeros for
/// what is not there, as a sparse file does.
final class _Claims extends ForwardingBackend {
  _Claims(super.inner, this._size);

  final int _size;

  /// The most bytes one ranged read asked for.
  int most = 0;

  @override
  Future<ObjectInfo?> head(String key) async =>
      (await super.head(key))?.copyWith(size: _size);

  @override
  Future<Uint8List> readRange(
    String key, {
    required int start,
    required int length,
  }) async {
    if (length > most) most = length;
    if (length > 64 << 20) throw StateError('asked for $length bytes at once');
    final there = await super.readRange(key, start: start, length: length);
    return Uint8List(length)..setAll(0, there);
  }
}

/// Cipher 1, counting its imports and its opens.
final class _Counting implements SealCipher {
  int imports = 0;
  int opens = 0;

  /// The imported keys that are not disposed.
  int live = 0;

  @override
  int get id => 1;

  @override
  int get nonceLength => 12;

  @override
  FutureOr<CipherKey> importKey(Uint8List keyBytes) {
    imports++;
    live++;
    return switch (testAes256Gcm.importKey(keyBytes)) {
      final CipherKey key => _CountedKey(this, key),
      final Future<CipherKey> key => key.then((key) => _CountedKey(this, key)),
    };
  }

  @override
  FutureOr<Uint8List> seal(
    CipherKey cipherKey,
    Uint8List nonce,
    Uint8List plaintext,
    Uint8List associatedData,
  ) => testAes256Gcm.seal(
    (cipherKey as _CountedKey).of,
    nonce,
    plaintext,
    associatedData,
  );

  @override
  FutureOr<Uint8List> open(
    CipherKey cipherKey,
    Uint8List nonce,
    Uint8List sealed,
    Uint8List associatedData,
  ) {
    opens++;
    return testAes256Gcm.open(
      (cipherKey as _CountedKey).of,
      nonce,
      sealed,
      associatedData,
    );
  }
}

final class _CountedKey implements CipherKey {
  _CountedKey(this._cipher, this.of);

  final _Counting _cipher;
  final CipherKey of;

  @override
  void dispose() {
    _cipher.live--;
    of.dispose();
  }
}

/// Cipher 1, keeping the very lists it was given and gave: what a caller
/// overwrites is seen here.
final class _Remembers implements SealCipher {
  /// The bytes of every key it imported.
  final List<Uint8List> keys = [];

  /// Every plaintext of a key's length it sealed.
  final List<Uint8List> dataKeys = [];

  /// Every plaintext it answered.
  final List<Uint8List> opened = [];

  @override
  int get id => 1;

  @override
  int get nonceLength => 12;

  @override
  FutureOr<CipherKey> importKey(Uint8List keyBytes) {
    keys.add(keyBytes);
    return testAes256Gcm.importKey(keyBytes);
  }

  @override
  FutureOr<Uint8List> seal(
    CipherKey cipherKey,
    Uint8List nonce,
    Uint8List plaintext,
    Uint8List associatedData,
  ) {
    if (plaintext.length == 32) dataKeys.add(plaintext);
    return testAes256Gcm.seal(cipherKey, nonce, plaintext, associatedData);
  }

  @override
  Future<Uint8List> open(
    CipherKey cipherKey,
    Uint8List nonce,
    Uint8List sealed,
    Uint8List associatedData,
  ) async {
    final plaintext = await testAes256Gcm.open(
      cipherKey,
      nonce,
      sealed,
      associatedData,
    );
    opened.add(plaintext);
    return plaintext;
  }
}

Matcher _unsupported(UnsupportedEncryptionReason reason, {int? found}) =>
    isA<UnsupportedEncryptionError>()
        .having((e) => e.reason, 'reason', reason)
        .having((e) => e.found, 'found', found);

final Matcher _corrupted = isA<CorruptedObjectError>();

Matcher _notGiven(int cipher) =>
    _unsupported(UnsupportedEncryptionReason.cipherNotGiven, found: cipher);

/// The error of a row's outcome, as the layer names it.
Matcher _errorOf(_Json outcome) {
  final found = outcome['found'] as int?;
  return switch (outcome['outcome']) {
    'frame' || 'badEntry' || 'end' => _corrupted,
    'badChunkExponent' => isA<InvalidHeaderError>(),
    'grant' || 'commitment' => isA<EncryptionKeyRejectedError>(),
    'illFormedPlace' => isArgumentError,
    'chunk' => isA<ChunkVerificationError>().having(
      (e) => e.chunkIndex,
      'chunkIndex',
      outcome['index'],
    ),
    'unknownSuite' => _unsupported(
      UnsupportedEncryptionReason.cipherNotGiven,
      found: found,
    ),
    'laterVersion' ||
    'unknownFlags' ||
    'laterGrant' ||
    'laterEntry' ||
    'laterFamilyName' => _unsupported(
      UnsupportedEncryptionReason.laterFormat,
      found: found,
    ),
    final other => throw StateError('no error for $other'),
  };
}

void runSealedObjectsBattery(
  String label,
  FutureOr<SealedStore> Function() create,
) {
  group('sealed objects: $label', () {
    late SealedStore made;
    late _Watched inner;
    late _Keys keys;
    late _Counting cipher;
    late SealedObjects sealed;

    SealedObjects over({String bucket = 'photos', SealCipher? writes}) =>
        SealedObjects(
          inner: inner,
          bucket: bucket,
          cipher: writes ?? cipher,
          wrappingKeys: keys,
          chunkExponent: 12,
        );

    setUp(() async {
      made = await create();
      inner = _Watched(made.store);
      keys = _Keys();
      cipher = _Counting();
      sealed = over();
    });
    tearDown(() async {
      sealed.dispose();
      await made.close();
    });

    Future<void> write(String key, int length) => sealed.write(
      key,
      Stream.value(_plaintext(length)),
      const WriteOptions(contentType: 'image/jpeg', metadata: {'title': 'x'}),
    );

    /// Stores [body] with [metadata] as the inner store's object at [key].
    Future<void> plant(
      String key,
      List<int> body,
      Map<String, String> metadata,
    ) => made.store.write(
      key,
      Uint8List.fromList(body),
      WriteOptions(metadata: metadata),
    );

    Future<Uint8List> streamed(String key) async => Uint8List.fromList([
      await for (final part in sealed.readStream(key)) ...part,
    ]);

    test('an object is what was written, by every read', () async {
      for (final length in [0, 1, 4095, 4096, 4097, 9000]) {
        final key = 'user/$length';
        await write(key, length);
        final plaintext = _plaintext(length);
        expect(await sealed.read(key), plaintext);
        expect(await streamed(key), plaintext);
        for (final (start, count) in [
          (0, 1),
          (0, length + 10),
          (4090, 10),
          (4096, 1),
          (length, 5),
          (length + 100, 5),
          (3, 0),
        ]) {
          final from = start < length ? start : length;
          final to = from + count < length ? from + count : length;
          expect(
            await sealed.readRange(key, start: start, length: count),
            start < length ? plaintext.sublist(from, to) : isEmpty,
            reason: '$length: $start+$count',
          );
        }
        final info = (await made.store.head(key))!;
        expect(sealed.isSealed(info), isTrue);
        final seen = sealed.describe(info);
        expect(seen.size, length);
        expect(seen.encrypted, isTrue);
        expect(seen.metadata, {'title': 'x'});
        expect(seen.contentType, 'image/jpeg');
        expect(info.size, length + 16 * ((length + 4095) ~/ 4096 + 1));
        expect(info.metadata.keys, unorderedEquals(['title', metaSeal]));
      }
    }, timeout: t(30));

    for (final row in (_refusals['codec']! as List<Object?>).cast<_Json>()) {
      test('refusal: ${row['name']}', () async {
        final bases = _refusals['bases']! as _Json;
        final base = bases[row['base']]! as _Json;
        final body = base64.decode((row['body'] ?? base['body'])! as String);
        final stored = row['storedLength']! as int;
        // The changed id names the same key, so the grant itself decides.
        keys.byId['k2'] = WrappingKey('k2', _vectorKey);
        final key = row['key']! as String;
        // A store tells the length of what it holds, so a body of another length
        // than its record is answered over an object of the record's length.
        await plant(
          key,
          body.length == stored ? body : Uint8List(stored),
          (row['metadata']! as _Json).cast<String, String>(),
        );
        if (body.length != stored) {
          inner = _Watched(_OtherBody(made.store, body));
        }
        expect((await inner.head(key))!.size, stored);
        final objects = over(bucket: row['bucket']! as String);
        addTearDown(objects.dispose);

        Future<void> check(Future<Object?> Function() read, _Json outcome) =>
            outcome['outcome'] == 'opens'
            ? read()
            : expectLater(read(), throwsA(_errorOf(outcome)));
        final whole = row['wholeRead']! as _Json;
        await check(() => objects.read(key), whole);
        await check(() => objects.readStream(key).drain<void>(), whole);
        await check(
          () => objects.readRange(key, start: 0, length: 1),
          row['rangeRead']! as _Json,
        );
        final info = (await made.store.head(key))!;
        const needsAKey = {
          'grant',
          'commitment',
          'illFormedPlace',
          'chunk',
          'end',
          'opens',
        };
        if (needsAKey.contains(whole['outcome'])) {
          expect(objects.describe(info).encrypted, isTrue);
        } else {
          expect(() => objects.describe(info), throwsA(_errorOf(whole)));
        }
      }, timeout: t(30));
    }

    test('a stream in any shape stores what one buffer stores, and its '
        'error stores nothing', () async {
      final plaintext = _plaintext(9000);
      List<List<int>> cut(int size) => [
        for (var i = 0; i < plaintext.length; i += size)
          plaintext.sublist(
            i,
            i + size < plaintext.length ? i + size : plaintext.length,
          ),
      ];
      final shapes = {
        'one buffer': [plaintext],
        'one byte an event': cut(1),
        'empty events between': [
          <int>[],
          for (final part in cut(700)) ...[part, <int>[]],
        ],
        'events above a chunk': cut(5000),
        'events of a chunk': cut(4096),
      };
      for (final MapEntry(key: shape, value: events) in shapes.entries) {
        // Fixed keys and salts are the codec's tests; here each write draws
        // its own, so the frame and the plaintext are compared.
        await sealed.write(
          'a',
          Stream.fromIterable(events),
          const WriteOptions(),
        );
        expect((await made.store.head('a'))!.size, 9064, reason: shape);
        expect(await sealed.read('a'), plaintext, reason: shape);
      }
      final before = await made.store.read('a');
      for (final key in ['a', 'new']) {
        for (final after in [0, 1, 5]) {
          Stream<List<int>> broken() async* {
            yield* Stream.fromIterable(cut(1000).take(after));
            throw const FormatException('its own');
          }

          await expectLater(
            sealed.write(key, broken(), const WriteOptions()),
            throwsFormatException,
            reason: '$key after $after events',
          );
        }
      }
      expect(await made.store.read('a'), before);
      expect(await made.store.exists('new'), isFalse);
    }, timeout: t(30));

    test('without a wrapping key a write stores nothing', () async {
      await write('a', 10);
      final before = await made.store.head('a');
      keys.now = null;
      for (final key in ['a', 'b']) {
        await expectLater(
          write(key, 20),
          throwsA(isA<EncryptionKeyMissingError>()),
        );
      }
      expect((await made.store.head('a'))?.etag, before?.etag);
      expect(await made.store.head('b'), isNull);
    });

    test('no key bytes are left in memory while the body of a write '
        'comes', () async {
      final remembering = _Remembers();
      final objects = over(writes: remembering);
      addTearDown(objects.dispose);
      var checked = false;
      Stream<List<int>> body() async* {
        yield _plaintext(5000);
        expect(remembering.keys, hasLength(2), reason: 'a grant and a chunk');
        expect(remembering.dataKeys, hasLength(1));
        for (final bytes in [...remembering.keys, ...remembering.dataKeys]) {
          expect(bytes, everyElement(0));
        }
        checked = true;
      }

      await objects.write('a', body(), const WriteOptions());
      expect(checked, isTrue);
      expect(await sealed.read('a'), _plaintext(5000));
    });

    test('a whole read leaves no chunk of plaintext behind, also when it '
        'fails', () async {
      await write('a', 9000);
      final body = await made.store.read('a');
      final remembering = _Remembers();
      final objects = over(writes: remembering);
      addTearDown(objects.dispose);
      expect(await objects.read('a'), _plaintext(9000));
      expect(remembering.opened.where((c) => c.length > 1000), hasLength(2));
      expect(remembering.opened.expand((c) => c), everyElement(0));

      // The record is bound to its key, so the body is damaged where it lies.
      remembering.opened.clear();
      await plant('a', [...body]..last ^= 1, {
        ...(await made.store.head('a'))!.metadata,
      });
      await expectLater(objects.read('a'), throwsA(_corrupted));
      expect(remembering.opened.where((c) => c.length > 1000), hasLength(2));
      expect(remembering.opened.expand((c) => c), everyElement(0));
    });

    test('a locked key: the size is known, and no body is read', () async {
      await write('a', 5000);
      expect(await sealed.readRange('a', start: 0, length: 1), [0]);
      keys.byId = {};
      inner.calls.clear();
      for (final read in [
        () => sealed.read('a'),
        () => sealed.readStream('a').drain<void>(),
        () => sealed.readRange('a', start: 0, length: 1),
      ]) {
        await expectLater(read(), throwsA(isA<EncryptionKeyMissingError>()));
      }
      expect(inner.calls, everyElement('head'));
      expect(sealed.describe((await made.store.head('a'))!).size, 5000);
      keys.byId = {'k1': keys.now!};
      cipher.imports = 0;
      expect(await sealed.readRange('a', start: 4999, length: 9), [230]);
      expect(cipher.imports, 2, reason: 'the kept seal went with the key');
    });

    test('no answer for a wrapping key takes every kept chunk key that came '
        'through it, and no other', () async {
      final other = WrappingKey('k2', _plaintext(32));
      keys.byId['k2'] = other;
      await write('a', 5000);
      await write('b', 5000);
      keys.now = other;
      await write('c', 5000);
      final asks = <String, Future<Object?> Function()>{
        'readRange': () => sealed.readRange('a', start: 0, length: 1),
        'read': () => sealed.read('a'),
        'readStream': () => sealed.readStream('a').drain<void>(),
        'askForKey': () async =>
            sealed.askForKey((await made.store.head('a'))!),
      };
      for (final MapEntry(key: name, value: ask) in asks.entries) {
        final first = keys.byId['k1']!;
        for (final key in ['a', 'b', 'c']) {
          await sealed.readRange(key, start: 0, length: 1);
        }
        expect(cipher.live, 3, reason: name);
        keys.byId.remove('k1');
        await expectLater(
          ask(),
          throwsA(isA<EncryptionKeyMissingError>()),
          reason: name,
        );
        await eventLoopTurn();
        expect(cipher.live, 1, reason: '$name: that of c');
        keys.byId['k1'] = first;
      }
      expect(
        await sealed.readRange('b', start: 4090, length: 10),
        _plaintext(5000).sublist(4090, 4100),
      );
    });

    test('another key under the same id is rejected', () async {
      await write('a', 10);
      keys.byId = {'k1': WrappingKey('k1', Uint8List(32))};
      await expectLater(
        sealed.read('a'),
        throwsA(isA<EncryptionKeyRejectedError>()),
      );
    });

    test('a range reads its chunks in one read, and opens a grant '
        'once', () async {
      await write('a', 3 * 4096 + 100);
      final kept = (await made.store.head('a'))!.etag != null;
      inner.calls.clear();
      cipher.opens = 0;
      expect(await sealed.readRange('a', start: 0, length: 2), [0, 1]);
      expect(inner.calls, ['head', 'range 0+4112']);
      expect(cipher.opens, 2, reason: 'the grant and the chunk');

      inner.calls.clear();
      cipher.opens = 0;
      await sealed.readRange('a', start: 5000, length: 10);
      expect(inner.calls, ['head', 'range 4112+4112']);
      expect(cipher.opens, kept ? 1 : 2);

      inner.calls.clear();
      cipher.opens = 0;
      await sealed.readRange('a', start: 3 * 4096, length: 1);
      expect(inner.calls, ['head', 'range 12336+132']);
      expect(cipher.opens, kept ? 2 : 3, reason: 'the last chunk and the end');

      if (!kept) return;
      inner.calls.clear();
      await sealed.readRange('a', start: 3 * 4096, length: 1);
      expect(inner.calls, ['head', 'range 12336+116'], reason: 'proven');
    });

    test('a range over a body that claims to be longer asks for 16 MiB at a '
        'time, and ends at the first false chunk', () async {
      await write('a', 10000);
      final claims = _Claims(made.store, _pow2of40);
      final long = SealedObjects(
        inner: claims,
        bucket: 'photos',
        cipher: cipher,
        wrappingKeys: keys,
        chunkExponent: 12,
      );
      addTearDown(long.dispose);
      await expectLater(
        long.readRange('a', start: 0, length: _pow2of40),
        throwsA(
          isA<ChunkVerificationError>().having((e) => e.chunkIndex, 'chunk', 2),
        ),
      );
      expect(claims.most, inInclusiveRange(1, 16 << 20));
    });

    test('a long range is what was written, whatever steps it is read '
        'in', () async {
      const length = (16 << 20) + 3 * 4096 + 5;
      final whole = _plaintext(length);
      await write('a', length);
      inner.calls.clear();
      expect(
        _firstDifference(
          await sealed.readRange('a', start: 4000, length: length),
          Uint8List.sublistView(whole, 4000),
        ),
        isNull,
      );
      expect(inner.calls.where((c) => c.startsWith('range')), hasLength(2));
      const some = (16 << 20) + 200;
      expect(
        _firstDifference(
          await sealed.readRange('a', start: 4000, length: some),
          Uint8List.sublistView(whole, 4000, 4000 + some),
        ),
        isNull,
      );
    }, timeout: t(30));

    test('ranges at once open one grant', () async {
      await write('a', 8 * 4096);
      final kept = (await made.store.head('a'))!.etag != null;
      cipher.imports = 0;
      final parts = await Future.wait([
        for (var i = 31; i >= 0; i--)
          sealed.readRange('a', start: i * 1024, length: 3),
      ]);
      final plaintext = _plaintext(8 * 4096);
      for (final (i, part) in parts.indexed) {
        final start = (31 - i) * 1024;
        expect(part, plaintext.sublist(start, start + 3));
      }
      if (kept) expect(cipher.imports, 2, reason: 'a grant key, a chunk key');
    }, timeout: t(30));

    test('one grant key and one chunk key are imported for each object, '
        'written and read', () async {
      for (var i = 0; i < 10; i++) {
        await write('small/$i', 20);
      }
      expect(cipher.imports, 20);
      for (var i = 0; i < 10; i++) {
        await sealed.read('small/$i');
      }
      expect(cipher.imports, 40);
    });

    test('an object replaced under a read is read whole, as one '
        'version', () async {
      Future<void> replace() async {
        await over(writes: testAes256Gcm).write(
          'a',
          Stream.value(Uint8List(7000)..fillRange(0, 7000, 9)),
          const WriteOptions(),
        );
      }

      for (final read in [
        () => sealed.read('a'),
        () => streamed('a'),
        () => sealed.readRange('a', start: 0, length: 9000),
      ]) {
        await write('a', 9000);
        inner.beforeBody = replace;
        expect(await read(), everyElement(9));
      }
    });

    test('a streamed read never goes on with another version', () async {
      final bases = _refusals['bases']! as _Json;
      final runs = bases['runs A']! as _Json;
      final body = base64.decode(runs['body']! as String);
      const key = 'user/u1/a.jpg';
      await plant(key, body, {metaSeal: runs['entry']! as String});
      final released = <int>[];
      // The store hands the new version's bytes after two chunks.
      final torn = _Torn(made.store, body.sublist(0, 2 * 4112), () async {
        await over(writes: testAes256Gcm)
            .write(key, Stream.value(_plaintext(1)), const WriteOptions());
      });
      final objects = SealedObjects(
        inner: torn,
        bucket: 'photos',
        cipher: cipher,
        wrappingKeys: keys,
        chunkExponent: 12,
      );
      await expectLater(
        objects.readStream(key).forEach(released.addAll),
        throwsA(isA<ReadError>()),
      );
      expect(released, _plaintext(8192));
    });

    test('a body of one chunk is one ranged read, and a longer one the '
        'stream', () async {
      for (final (length, stored) in [(0, 16), (1, 33), (4096, 4128)]) {
        await write('a', length);
        for (final read in [sealed.read, streamed]) {
          inner.calls.clear();
          expect(await read('a'), _plaintext(length));
          expect(inner.calls, ['head', 'range 0+${stored + 1}']);
        }
      }
      await write('a', 4097);
      for (final read in [sealed.read, streamed]) {
        inner.calls.clear();
        expect(await read('a'), _plaintext(4097));
        expect(inner.calls, ['head', 'stream']);
      }
    });

    test('a ranged read of a whole body refuses what the stream of it '
        'refuses', () async {
      await write('a', 10);
      final whole = await made.store.read('a');
      final flipped = Uint8List.fromList(whole)..[3] ^= 1;
      for (final (what, body, refusal) in <(String, List<int>, Matcher)>[
        ('one byte less', whole.sublist(0, whole.length - 1), _corrupted),
        ('one byte more', [...whole, 0], _corrupted),
        ('much more', [...whole, ...Uint8List(9000)], _corrupted),
        ('nothing', [], _corrupted),
        ('the chunk cut', whole.sublist(0, 20), _corrupted),
        ('a bit changed', flipped, isA<ChunkVerificationError>()),
      ]) {
        // The record still tells the length of the whole body.
        final other = _OtherBody(made.store, Uint8List.fromList(body));
        final objects = SealedObjects(
          inner: other,
          bucket: 'photos',
          cipher: cipher,
          wrappingKeys: keys,
          chunkExponent: 12,
        );
        final info = (await other.head('a'))!;
        final seal = await objects.open(
          'a',
          info,
          (_, _) => throw UnimplementedError(),
        );
        Object? byStream;
        try {
          await seal.openWhole(other.readStream('a')).drain<void>();
        } on Exception catch (failure) {
          byStream = sealErrorOf('a', failure);
        }
        seal.dispose();
        expect(byStream, refusal, reason: what);
        for (final read in [
          () => objects.read('a'),
          () => objects.readStream('a').drain<void>(),
        ]) {
          await expectLater(
            read(),
            throwsA(
              isA<StorageError>().having((e) => '$e', 'text', '$byStream'),
            ),
            reason: what,
          );
        }
        expect(other.most, lessThanOrEqualTo(whole.length + 1), reason: what);
        objects.dispose();
      }
    });

    test('a byte after the end of a body, which its record does not count, is '
        'refused by both whole reads, of one chunk and of several', () async {
      for (final (length, path) in [
        (0, 'range'),
        (10, 'range'),
        (4096, 'range'),
        (4097, 'stream'),
        (8192, 'stream'),
        (9000, 'stream'),
      ]) {
        await write('a', length);
        final whole = await made.store.read('a');
        final longer = Uint8List.fromList([...whole, 0]);
        final watched = _Watched(_OtherBody(made.store, longer));
        expect((await watched.head('a'))!.size, whole.length);
        final objects = SealedObjects(
          inner: watched,
          bucket: 'photos',
          cipher: cipher,
          wrappingKeys: keys,
          chunkExponent: 12,
        );
        for (final read in [
          () => objects.read('a'),
          () => objects.readStream('a').drain<void>(),
        ]) {
          watched.calls.clear();
          await expectLater(
            read(),
            throwsA(_corrupted),
            reason: '$length bytes',
          );
          expect(watched.calls.first, 'head');
          expect(watched.calls[1], startsWith(path), reason: '$length bytes');
        }
        objects.dispose();
      }
    });

    test('an object replaced under the read of its one chunk is read as the '
        'new one', () async {
      for (final (before, after) in [
        (10, 11),
        (10, 9),
        (10, 9000),
        (9000, 10),
      ]) {
        for (final read in [sealed.read, streamed]) {
          await write('a', before);
          inner.beforeBody = () => write('a', after);
          expect(await read('a'), _plaintext(after), reason: '$before, $after');
          expect(inner.beforeBody, isNull);
        }
      }
    });

    test('an object whose body went bad is told from one that '
        'changed', () async {
      await write('a', 9000);
      final info = (await made.store.head('a'))!;
      final body = await made.store.read('a');
      body[5000] ^= 1;
      await plant('a', body, info.metadata);
      final damaged = throwsA(
        isA<ChunkVerificationError>().having((e) => e.chunkIndex, 'index', 1),
      );
      await expectLater(sealed.read('a'), damaged);
      await expectLater(sealed.readStream('a').drain<void>(), damaged);
      await expectLater(sealed.readRange('a', start: 4096, length: 1), damaged);
      expect(await sealed.readRange('a', start: 0, length: 1), [0]);
    });

    test('a range past the end of a cut body fails', () async {
      await write('a', 9000);
      final info = (await made.store.head('a'))!;
      final body = await made.store.read('a');
      await plant('a', body.sublist(0, 4112 + 4112), info.metadata);
      for (final start in [8192, 20000]) {
        await expectLater(
          sealed.readRange('a', start: start, length: 1),
          throwsA(isA<ChunkVerificationError>()),
        );
      }
      expect(await sealed.readRange('a', start: 0, length: 1), [0]);
    });

    test('an object that lost its entry is not served', () async {
      await write('a', 10);
      await plant('a', await made.store.read('a'), const {});
      await expectLater(sealed.read('a'), throwsA(isA<NoLongerSealed>()));
    });

    test('an object with runs is read right', () async {
      final bases = _refusals['bases']! as _Json;
      final runs = bases['runs A']! as _Json;
      const key = 'user/u1/a.jpg';
      await plant(key, base64.decode(runs['body']! as String), {
        metaSeal: runs['entry']! as String,
      });
      expect(await sealed.read(key), _plaintext(8193));
      expect(
        await sealed.readRange(key, start: 4000, length: 5000),
        _plaintext(8193).sublist(4000),
      );
    });

    test('a grant for another place opens there alone', () async {
      await write('a', 5000);
      final info = (await made.store.head('a'))!;
      final seal = await sealed.open(
        'a',
        info,
        (offset, length) =>
            made.store.readRange('a', start: offset, length: length),
        proveLength: true,
      );
      addTearDown(seal.dispose);
      expect(seal.lengthProven, isTrue);
      expect(seal.etag, info.etag);
      final body = await made.store.read('a');
      final entry = (await sealed.entryFor(seal, 'b'))!;
      await plant('b', body, {metaSeal: entry});
      expect(await sealed.read('b'), _plaintext(5000));
      await plant('a', body, {metaSeal: entry});
      await expectLater(
        sealed.read('a'),
        throwsA(isA<EncryptionKeyRejectedError>()),
      );
      expect(
        SealEntry.of({metaSeal: entry})!.header.bytes,
        seal.entry.header.bytes,
      );
      keys.now = null;
      await expectLater(
        sealed.entryFor(seal, 'c'),
        throwsA(
          isA<EncryptionKeyMissingError>().having((e) => e.key, 'key', 'c'),
        ),
      );
    });

    test('the longest entry with no run table is 244 characters', () async {
      keys.now = WrappingKey('k' * 40, _vectorKey);
      await write('a', 1);
      final entry = (await made.store.head('a'))!.metadata[metaSeal]!;
      expect(entry, hasLength(metaSealLongestValue));
    });

    test('a cipher that was not given is refused before a length no body has, '
        "and the body's cipher before the grant's", () async {
      await write('a', 1);
      final fields = (await made.store.head('a'))!.metadata[metaSeal]!
          .split('.');
      // The body's cipher is byte 5 of the header, the grant's byte 2 of it.
      String naming({required int body, required int grant}) {
        String changed(String field, int at, int cipher) => base64Url
            .encode(base64Url.decode(base64Url.normalize(field))..[at] = cipher)
            .replaceAll('=', '');
        return '1.${changed(fields[1], 5, body)}'
            '.${changed(fields[2], 2, grant)}';
      }

      final own = cipher.id;
      for (final (body, grant, length, refusal) in [
        // Five bytes are the length of no body: the frame refuses it alone.
        (own, own, 5, _corrupted),
        (130, own, 5, _notGiven(130)),
        (own, 131, 5, _notGiven(131)),
        (130, 131, 5, _notGiven(130)),
        (131, 130, 17, _notGiven(131)),
      ]) {
        await made.store.write(
          'a',
          Uint8List(length),
          WriteOptions(
            metadata: {metaSeal: naming(body: body, grant: grant)},
          ),
        );
        final reason = 'ciphers $body and $grant over $length bytes';
        await expectLater(sealed.read('a'), throwsA(refusal), reason: reason);
        final info = (await made.store.head('a'))!;
        expect(() => sealed.describe(info), throwsA(refusal), reason: reason);
      }
    });

    test('a cipher that was not given names its number', () async {
      await over(writes: testOwnCipher)
          .write('a', Stream.value([1]), const WriteOptions());
      await expectLater(
        sealed.read('a'),
        throwsA(
          _unsupported(UnsupportedEncryptionReason.cipherNotGiven, found: 200),
        ),
      );
      final both = SealedObjects(
        inner: inner,
        bucket: 'photos',
        cipher: cipher,
        wrappingKeys: keys,
        chunkExponent: 12,
        alsoReads: [testOwnCipher],
      );
      expect(await both.read('a'), [1]);
    });

    test('kept seals: 32, and each disposed once no call uses it', () async {
      final sessions = SealSessions();
      final disposed = <int>[];
      Future<void> use(int i, [Future<void>? until]) => sessions.use(
        _sessionOf(i),
        () async => _sealOf(() => disposed.add(i)),
        (_) async => until,
      );
      final held = Completer<void>();
      final first = use(0, held.future);
      for (var i = 1; i <= 32; i++) {
        await use(i);
      }
      expect(disposed, isEmpty, reason: 'the first is out, and in use');
      held.complete();
      await first;
      await null;
      expect(disposed, [0]);
      await use(1);
      await use(33);
      await null;
      expect(disposed, [0, 2], reason: 'the least recently used goes');
      sessions.close();
      await null;
      expect(disposed, hasLength(34));
    });

    test(
      'a seal opened after the close is disposed with its last use',
      () async {
        final sessions = SealSessions();
        final disposed = <int>[];
        final opened = Completer<void>();
        final held = Completer<void>();
        Future<int> use(int i) => sessions.use(_sessionOf(i), () async {
          await opened.future;
          return _sealOf(() => disposed.add(i));
        }, (_) => held.future.then((_) => i));
        // One read is opening its seal at the close, and one begins after it.
        final before = use(1);
        sessions.close();
        final after = use(2);
        opened.complete();
        await eventLoopTurn();
        expect(disposed, isEmpty, reason: 'both are in use');
        held.complete();
        expect(await Future.wait([before, after]), [1, 2]);
        await eventLoopTurn();
        expect(disposed, unorderedEquals([1, 2]));
      },
    );
  });
}

final class _TellingKey implements CipherKey {
  _TellingKey(this._tell);

  final void Function() _tell;

  @override
  void dispose() => _tell();
}

SealSessionId _sessionOf(int i) =>
    (key: '$i', etag: 'etag', length: 16, entry: 'entry', wrappingKeyId: 'k1');

OpenSeal _sealOf(void Function() onDispose) {
  final base = (_refusals['bases']! as _Json)['N 4097']! as _Json;
  return OpenSeal(
    key: 'a',
    entry: SealEntry.of({metaSeal: base['entry']! as String})!,
    frame: sealFrame(storedLength: 16, chunkExponent: 12)!,
    etag: 'etag',
    cipher: testAes256Gcm,
    chunkKeys: [_TellingKey(onDispose)],
    stored: (_, _) => throw UnimplementedError(),
  );
}

/// A store that answers [_body] for the body of every object, whatever their
/// records say.
final class _OtherBody extends ForwardingBackend {
  _OtherBody(super.inner, this._body);

  final Uint8List _body;

  /// The most bytes a ranged read answered.
  int most = 0;

  @override
  Future<Uint8List> readRange(
    String key, {
    required int start,
    required int length,
  }) async {
    final from = start < _body.length ? start : _body.length;
    final to = from + length < _body.length ? from + length : _body.length;
    if (to - from > most) most = to - from;
    return _body.sublist(from, to);
  }

  @override
  Stream<List<int>> readStream(String key) => Stream.value(_body);
}

/// A store whose next streamed read gives [_first], runs [_then], and gives no
/// more.
final class _Torn extends ForwardingBackend {
  _Torn(super.inner, this._first, this._then);

  final Uint8List _first;
  final Future<void> Function() _then;

  @override
  Stream<List<int>> readStream(String key) async* {
    yield _first;
    await _then();
  }
}
