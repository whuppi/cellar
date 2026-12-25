/// A cellar with no encryption over a bucket that a cellar with encryption
/// wrote: the stored bytes of an encrypted object are never handed out as its
/// content, and the plain objects beside it stay usable. Runs on the native
/// suite and on the web suite.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart';
import 'package:cellar/src/rules/key_validation.dart' show encryptedStateKey;
import 'package:cellar/testing.dart' show MemoryPartStore;
import 'package:test/test.dart';

import '../harness/fake_encryptor.dart';

final _secret = Uint8List.fromList(utf8.encode('the secret text'));
final _open = Uint8List.fromList(utf8.encode('the open text'));

final _lockedOut = throwsA(isA<EncryptionKeyMissingError>());

/// A store that counts the reads of information and of bytes it is asked for.
final class _Counting extends ForwardingBackend {
  _Counting(super.inner);

  final List<String> calls = [];

  @override
  BackendCapabilities get capabilities => inner.capabilities;

  @override
  Future<ObjectInfo?> head(String key) {
    calls.add('head $key');
    return super.head(key);
  }

  @override
  Future<Uint8List> read(String key) {
    calls.add('read $key');
    return super.read(key);
  }
}

void registerLockedTests() {
  group('a cellar without encryption over encrypted objects', () {
    late MemoryPartStore medium;
    late List<String> notices;

    setUp(() {
      medium = MemoryPartStore();
      notices = [];
    });

    StorageBackend raw() => PartStoreBackend(store: medium);

    Future<Cellar> opened(
      StorageBackend backend, {
      CellarEncryption? encryption,
    }) async {
      final cellar = Cellar.withBackends(
        {'main': backend},
        defaultBucket: 'main',
        encryption: encryption,
        onNotice: notices.add,
      );
      await cellar.open();
      addTearDown(cellar.dispose);
      return cellar;
    }

    CellarEncryption encryption(EncryptionKeyResolver resolver) =>
        CellarEncryption(encryptor: FakeEncryptor(), keyResolver: resolver);

    /// `secret` stored encrypted and `open` stored plain, by a cellar with
    /// encryption.
    Future<void> seed() async {
      final cellar = await opened(
        raw(),
        encryption: encryption(const FixedKeyResolver('key')),
      );
      await cellar.write(
        'secret',
        _secret,
        contentType: 'a/b',
        metadata: const {'m': '1'},
      );
      await cellar.write('open', _open, encrypt: false);
      await cellar.dispose();
      notices.clear();
    }

    Future<Uint8List> stored(String key) => raw().read(key);

    test('every read of an encrypted object throws, and head and the listing '
        'say what it is', () async {
      await seed();
      final cellar = await opened(raw());

      await expectLater(cellar.read('secret'), _lockedOut);
      await expectLater(cellar.readStream('secret').drain<void>(), _lockedOut);
      await expectLater(
        cellar.readRange('secret', start: 0, length: 4),
        _lockedOut,
      );
      expect((await cellar.head('secret'))!.encrypted, isTrue);
      final listed = {
        for (final info in await cellar.list('')) info.key: info.encrypted,
      };
      expect(listed, {'secret': true, 'open': false});
      expect(notices, hasLength(1));
      expect(notices.single, contains('"main"'));
    });

    test('a plain object of the same bucket reads, copies and moves', () async {
      await seed();
      final cellar = await opened(raw());

      expect(await cellar.read('open'), _open);
      expect((await cellar.head('open'))!.encrypted, isFalse);
      await cellar.copy('open', 'open2');
      await cellar.move('open2', 'open3');
      expect(await cellar.read('open3'), _open);
      expect(await cellar.exists('open2'), isFalse);
    });

    test('a missing object is not found', () async {
      await seed();
      final cellar = await opened(raw());
      final notFound = throwsA(isA<ObjectNotFoundError>());

      await expectLater(cellar.read('none'), notFound);
      await expectLater(cellar.readStream('none').drain<void>(), notFound);
      await expectLater(cellar.copy('none', 'x'), notFound);
      await expectLater(cellar.move('none', 'x'), notFound);
    });

    test('a copy and a move of an encrypted object are refused, and change '
        'nothing', () async {
      await seed();
      final before = await stored('secret');
      final cellar = await opened(raw());

      await expectLater(cellar.copy('secret', 'k2'), _lockedOut);
      await expectLater(cellar.move('secret', 'k2'), _lockedOut);
      await expectLater(cellar.copyPrefix('sec', 'k2'), _lockedOut);
      await expectLater(cellar.movePrefix('sec', 'k2'), _lockedOut);

      expect(await cellar.listKeys(''), unorderedEquals(['open', 'secret']));
      expect(await stored('secret'), before);
      await cellar.dispose();
      final again = await opened(
        raw(),
        encryption: encryption(const FixedKeyResolver('key')),
      );
      expect(await again.read('secret'), _secret);
    });

    test('a write over the key and a delete work', () async {
      await seed();
      final cellar = await opened(raw());

      await cellar.write('secret', _open);
      expect(await cellar.read('secret'), _open);
      expect((await cellar.head('secret'))!.encrypted, isFalse);
      await cellar.delete('secret');
      expect(await cellar.exists('secret'), isFalse);
    });

    test('a metadata change keeps an encrypted object readable with its '
        'encryption', () async {
      await seed();
      final cellar = await opened(raw());
      await cellar.replaceMetadata(
        'secret',
        contentType: 'c/d',
        metadata: {'n': '2'},
      );
      await expectLater(cellar.read('secret'), _lockedOut);
      await cellar.dispose();

      final again = await opened(
        raw(),
        encryption: encryption(const FixedKeyResolver('key')),
      );
      expect(await again.read('secret'), _secret);
      expect((await again.head('secret'))!.metadata, {'n': '2'});
    });

    test('an object 1.0.0 encrypted, known by its bare name, is refused, and '
        'keeps being one after a metadata change', () async {
      final encryptor = FakeEncryptor();
      await raw().write(
        'old',
        await encryptor.encryptBytes(_secret, 'key'),
        WriteOptions(
          metadata: {
            'encrypted': 'true',
            'originalSize': '${_secret.length}',
            'm': '1',
          },
        ),
      );
      // The open with encryption writes the mark, with the birth 1.
      await (await opened(
        raw(),
        encryption: encryption(const FixedKeyResolver('key')),
      )).dispose();
      notices.clear();

      final cellar = await opened(raw());
      await expectLater(cellar.read('old'), _lockedOut);
      expect((await cellar.head('old'))!.encrypted, isTrue);
      await cellar.replaceMetadata('old', metadata: {'n': '2'});
      await expectLater(cellar.read('old'), _lockedOut);
      await cellar.dispose();

      final again = await opened(
        raw(),
        encryption: encryption(const FixedKeyResolver('key')),
      );
      expect(await again.read('old'), _secret);
    });

    test('a bucket with no mark costs one look at the open and none at a '
        'read', () async {
      await raw().write('k', _open);
      final counting = _Counting(raw());
      final cellar = await opened(counting);

      expect(
        counting.calls.where((c) => c.endsWith(encryptedStateKey)),
        hasLength(1),
      );
      expect(notices, isEmpty);
      counting.calls.clear();
      expect(await cellar.read('k'), _open);
      expect(counting.calls, ['read k']);
    });

    for (final (what, mark) in [
      ('damaged', '{"v":'),
      ('from a newer major version', '{"v":99,"born":99}'),
    ]) {
      test('a mark that is $what does not fail the open', () async {
        await seed();
        await raw().write(
          encryptedStateKey,
          Uint8List.fromList(utf8.encode(mark)),
        );

        final cellar = await opened(raw());

        expect(notices, hasLength(1));
        await expectLater(cellar.read('secret'), _lockedOut);
        expect(await cellar.read('open'), _open);
      });
    }

    test('a stack that brings its own encryption layer is left as it '
        'is', () async {
      await seed();
      final layer = EncryptedBackend(
        inner: raw(),
        encryptor: FakeEncryptor(),
        keyResolver: const FixedKeyResolver('key'),
      );
      final cellar = await opened(ForwardingBackend(layer));

      expect(await cellar.read('secret'), _secret);
      expect(notices, isEmpty);
    });

    test('moveBucket stops at an encrypted object and leaves it in its '
        'bucket', () async {
      await seed();
      final other = MemoryPartStore();
      final cellar = Cellar.withBackends({
        'main': raw(),
        'other': PartStoreBackend(store: other),
      }, defaultBucket: 'main');
      await cellar.open();
      addTearDown(cellar.dispose);

      await expectLater(
        cellar.moveBucket(fromBucket: 'main', toBucket: 'other'),
        throwsA(
          isA<CapabilityMissingError>().having(
            (e) => e.capability,
            'capability',
            'encryption',
          ),
        ),
      );
      expect(await cellar.exists('secret'), isTrue);
      expect(await cellar.exists('secret', bucket: 'other'), isFalse);
    });
  });
}
