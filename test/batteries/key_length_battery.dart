/// A key may have at most 320 characters: a call that would create a longer
/// one is refused before the backend is called, and a key stored longer by an
/// older build is still read, listed and deleted, and overwritten once a head
/// finds it. Every stack the front API meets runs these checks: each runner
/// calls [runKeyLengthBattery] once for each of its stacks.
library;

import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart';
import 'package:test/test.dart';

Uint8List _bytes(String text) => Uint8List.fromList(text.codeUnits);

String _chars(int n, [String ch = 'a']) => ch * n;

/// A backend that counts the calls that change what it stores.
final class _CountingBackend extends ForwardingBackend {
  _CountingBackend(super.inner);

  int mutations = 0;

  @override
  Future<void> write(
    String key,
    Uint8List bytes, [
    WriteOptions options = const WriteOptions(),
  ]) {
    mutations++;
    return super.write(key, bytes, options);
  }

  @override
  Future<void> writeStream(
    String key,
    Stream<List<int>> byteStream, [
    WriteOptions options = const WriteOptions(),
  ]) {
    mutations++;
    return super.writeStream(key, byteStream, options);
  }

  @override
  Future<void> copy(String sourceKey, String destKey) {
    mutations++;
    return super.copy(sourceKey, destKey);
  }

  @override
  Future<void> replaceMetadata(
    String key, {
    String? contentType,
    Map<String, String> metadata = const {},
    String? ifMatch,
  }) {
    mutations++;
    return super.replaceMetadata(
      key,
      contentType: contentType,
      metadata: metadata,
      ifMatch: ifMatch,
    );
  }

  @override
  Future<void> delete(String key, {String? ifMatch}) {
    mutations++;
    return super.delete(key, ifMatch: ifMatch);
  }
}

Matcher _tooLong(int length) => isA<KeyTooLongError>()
    .having((e) => e.length, 'length', length)
    .having((e) => e.limit, 'limit', 320);

/// A stack the length checks run over: `backend` is the outermost
/// StorageBackend, the one the front API wraps, and `close` releases it.
typedef KeyLengthStack = ({
  StorageBackend backend,
  Future<void> Function() close,
});

/// The stack of [backend] alone, closed by its own dispose.
KeyLengthStack keyLengthStackOf(StorageBackend backend) =>
    (backend: backend, close: backend.dispose);

/// Runs the length checks over the stack [create] builds for the bucket it is
/// given, a fresh one for each test, under the name [label].
void runKeyLengthBattery(
  String label,
  Future<KeyLengthStack> Function(String bucket) create,
) {
  group('a key of at most 320 characters on $label', () {
    late KeyLengthStack stack;
    late _CountingBackend backend;
    late StorageScope scope;

    setUp(() async {
      stack = await create('main');
      backend = _CountingBackend(stack.backend);
      scope = StorageScope(backend);
    });

    tearDown(() => stack.close());

    test('a key of 320 characters is written, read, listed and deleted; 321 is '
        'refused, and the backend is not called', () async {
      await scope.write(_chars(320), _bytes('x'));
      expect(await scope.read(_chars(320)), _bytes('x'));
      expect(
        [
          for (final info in (await scope.listPage('', limit: 10)).entries)
            info.key,
        ],
        [_chars(320)],
      );
      await scope.delete(_chars(320));
      expect(await stack.backend.exists(_chars(320)), isFalse);

      final before = backend.mutations;
      await expectLater(
        scope.write(_chars(321), _bytes('y')),
        throwsA(_tooLong(321)),
      );
      expect(backend.mutations, before);
      expect(await stack.backend.exists(_chars(321)), isFalse);
    });

    test('a streamed write of 321 characters is refused before any byte is '
        'read', () async {
      var read = false;
      final body = Stream<List<int>>.multi((controller) async {
        read = true;
        await controller.close();
      });
      await expectLater(
        scope.writeStream(_chars(321), body),
        throwsA(_tooLong(321)),
      );
      expect(read, isFalse);
      expect(backend.mutations, 0);
    });

    test('a copy onto a key of 321 characters is refused and the source '
        'stays', () async {
      await scope.write('source', _bytes('kept'));
      final before = backend.mutations;

      await expectLater(
        scope.copy('source', _chars(321)),
        throwsA(_tooLong(321)),
      );
      expect(backend.mutations, before);
      expect(await scope.read('source'), _bytes('kept'));
    });

    test(
      'a copy into another scope onto a key of 321 characters is refused and '
      'the source stays',
      () async {
        await scope.write('source', _bytes('kept'));
        final other = StorageScope(stack.backend, keyPrefix: 'q');
        final before = backend.mutations;

        await expectLater(
          scope.copyToScope('source', other, _chars(319)),
          throwsA(_tooLong(321)),
        );
        expect(backend.mutations, before);
        expect(await scope.read('source'), _bytes('kept'));
      },
    );

    test('a move onto a key of 321 characters is refused and the source '
        'stays', () async {
      await scope.write('source', _bytes('kept'));

      await expectLater(
        scope.move('source', _chars(321)),
        throwsA(_tooLong(321)),
      );
      expect(await scope.read('source'), _bytes('kept'));
    });

    test(
      'a metadata change of a missing key of 321 characters stays not found, '
      'and creates nothing',
      () async {
        await expectLater(
          scope.replaceMetadata(_chars(321), contentType: 'a/b'),
          throwsA(isA<ObjectNotFoundError>()),
        );
        expect(await stack.backend.exists(_chars(321)), isFalse);
      },
    );

    test(
      'an object stored under a key of 321 characters by an older build is '
      'read, listed, deleted, and its metadata and bytes are overwritten',
      () async {
        await stack.backend.write(_chars(321), _bytes('old'));

        expect(await scope.read(_chars(321)), _bytes('old'));
        expect(await scope.exists(_chars(321)), isTrue);
        expect([
          for (final info in (await scope.listPage('', limit: 10)).entries)
            info.key,
        ], contains(_chars(321)));

        await scope.replaceMetadata(_chars(321), contentType: 'a/b');
        expect((await scope.head(_chars(321)))!.contentType, 'a/b');
        await scope.write(_chars(321), _bytes('new'));
        expect(await scope.read(_chars(321)), _bytes('new'));

        await scope.delete(_chars(321));
        expect(await scope.exists(_chars(321)), isFalse);
      },
    );

    test('the copy of an object under a key of 321 characters onto a short '
        'key lands, and onto another long key is refused', () async {
      await stack.backend.write(_chars(321), _bytes('old'));

      await scope.copy(_chars(321), 'short');
      expect(await scope.read('short'), _bytes('old'));

      await expectLater(
        scope.copy('short', _chars(321, 'b')),
        throwsA(_tooLong(321)),
      );
    });

    test('the scope prefix counts: a short key under a long prefix is '
        'refused', () async {
      final prefixed = StorageScope(backend, keyPrefix: _chars(300, 'p'));
      await expectLater(
        prefixed.write(_chars(30, 'k'), _bytes('x')),
        throwsA(_tooLong(331)),
      );
      expect(backend.mutations, 0);
    });

    test('a copy of a prefix whose one destination is over the limit moves '
        'nothing', () async {
      final cellar = Cellar.withBackends({
        'main': stack.backend,
      }, defaultBucket: 'main');
      addTearDown(cellar.dispose);
      await cellar.open();
      await cellar.write('src/a', _bytes('a'));
      await cellar.write('src/b', _bytes('b'));

      await expectLater(
        cellar.copyPrefix('src/', '${_chars(319, 'y')}/'),
        throwsA(_tooLong(321)),
      );
      expect(await cellar.exists('src/a'), isTrue);
      expect(await cellar.exists('src/b'), isTrue);
      expect(await cellar.exists('${_chars(319, 'y')}/a'), isFalse);
    });

    test('a move of a prefix whose one destination is over the limit moves '
        'nothing', () async {
      final cellar = Cellar.withBackends({
        'main': stack.backend,
      }, defaultBucket: 'main');
      addTearDown(cellar.dispose);
      await cellar.open();
      await cellar.write('src/a', _bytes('a'));
      await cellar.write('src/b', _bytes('b'));

      await expectLater(
        cellar.movePrefix('src/', '${_chars(319, 'y')}/'),
        throwsA(_tooLong(321)),
      );
      expect(await cellar.exists('src/a'), isTrue);
      expect(await cellar.exists('src/b'), isTrue);
    });

    for (final (name, call) in <(String, Future<void> Function(StorageScope))>[
      ('a write', (s) => s.write('k', _bytes('x'))),
      (
        'a streamed write',
        (s) => s.writeStream('k', Stream.value(_bytes('x').toList())),
      ),
      ('a copy', (s) => s.copy('src', 'k')),
    ]) {
      test('$name and a delete of the same key made at once reach the backend '
          'in the order they were made', () async {
        final recorder = _RecordingBackend(stack.backend);
        final scope = StorageScope(recorder);
        await scope.write('src', _bytes('s'));
        recorder.log.clear();

        final creating = call(scope);
        final deleting = scope.delete('k');
        await Future.wait([creating, deleting]);

        final deleted = recorder.log.indexOf('delete k');
        final created = recorder.log.indexWhere(
          (entry) => entry.endsWith(' k') && !entry.startsWith('delete'),
        );
        expect(deleted, isNonNegative, reason: recorder.log.toString());
        expect(created, lessThan(deleted), reason: recorder.log.toString());
      });
    }

    test(
      'a move onto a key within the limit, on a backend with a mover, reaches '
      'the backend in the order it was made, before a delete of that key',
      () async {
        if (stack.backend.capabilities.mover == null) {
          markTestSkipped('this stack offers no mover');
          return;
        }
        final recorder = _RecordingBackend(stack.backend);
        final scope = StorageScope(recorder);
        await scope.write('src', _bytes('s'));
        recorder.log.clear();

        final moving = scope.move('src', 'k');
        final deleting = scope.delete('k');
        await Future.wait([moving, deleting]);

        expect(
          recorder.log.indexOf('move src k'),
          lessThan(recorder.log.indexOf('delete k')),
          reason: recorder.log.toString(),
        );
      },
    );

    test('a copy of 321 characters into another bucket is refused, and the '
        'source stays', () async {
      final second = await create('b');
      addTearDown(second.close);
      final cellar = Cellar.withBackends({
        'main': stack.backend,
        'b': second.backend,
      }, defaultBucket: 'main');
      addTearDown(cellar.dispose);
      await cellar.open();
      await cellar.write('src', _bytes('s'));

      await expectLater(
        cellar.copy('src', _chars(321), toBucket: 'b'),
        throwsA(_tooLong(321)),
      );
      expect(await cellar.read('src'), _bytes('s'));
      expect(await cellar.exists(_chars(321), bucket: 'b'), isFalse);
    });

    test('a move of 321 characters into another bucket is refused, and the '
        'source stays', () async {
      final second = await create('b');
      addTearDown(second.close);
      final cellar = Cellar.withBackends({
        'main': stack.backend,
        'b': second.backend,
      }, defaultBucket: 'main');
      addTearDown(cellar.dispose);
      await cellar.open();
      await cellar.write('src', _bytes('s'));

      await expectLater(
        cellar.move('src', _chars(321), toBucket: 'b'),
        throwsA(_tooLong(321)),
      );
      expect(await cellar.read('src'), _bytes('s'));
    });

    test(
      'an old key of 500 characters, stored straight through the backend, is '
      'read, listed, overwritten, has its metadata replaced, is copied and '
      'moved to short keys, is refused as a copy onto a fresh long key and '
      'allowed onto an existing one, and is deleted',
      () async {
        final old = _chars(500, 'o');
        final other = _chars(500, 'p');
        await stack.backend.write(old, _bytes('old'));
        await stack.backend.write(other, _bytes('other'));

        expect(await scope.read(old), _bytes('old'));
        expect((await scope.head(old))!.size, 3);
        expect([
          for (final info in (await scope.listPage('', limit: 10)).entries)
            info.key,
        ], containsAll([old, other]));

        await scope.write(old, _bytes('new'));
        expect(await scope.read(old), _bytes('new'));
        await scope.replaceMetadata(old, contentType: 'a/b');
        expect((await scope.head(old))!.contentType, 'a/b');

        await scope.copy(old, 'short-copy');
        expect(await scope.read('short-copy'), _bytes('new'));

        await expectLater(
          scope.copy(old, _chars(500, 'q')),
          throwsA(_tooLong(500)),
        );
        expect(await scope.read(old), _bytes('new'));
        expect(await scope.exists(_chars(500, 'q')), isFalse);

        await scope.copy(old, other);
        expect(await scope.read(other), _bytes('new'));

        await scope.move(old, 'short-moved');
        expect(await scope.read('short-moved'), _bytes('new'));
        expect(await scope.exists(old), isFalse);

        await scope.delete(other);
        expect(await scope.exists(other), isFalse);
        await scope.delete('short-moved');
        await scope.delete('short-copy');
      },
    );

    test('a refusal under no prefix names the key, its length and the limit in '
        'the words of the limit alone', () {
      final error = KeyTooLongError(_chars(321), length: 321, limit: 320);
      expect(
        error.message,
        'the key is 321 characters long; a key may have 320 at most',
      );
    });

    test('a refusal under a scope prefix says that the length counts the '
        'prefix', () async {
      final scope = StorageScope(stack.backend, keyPrefix: 'p');
      await expectLater(
        scope.write(_chars(320), _bytes('x')),
        throwsA(
          isA<KeyTooLongError>()
              .having((e) => e.length, 'length', 322)
              .having(
                (e) => e.message,
                'message',
                contains('with the prefix of its scope'),
              ),
        ),
      );
    });
  });
}

/// A backend that logs the calls that change it, in the order they arrive.
final class _RecordingBackend extends ForwardingBackend implements ObjectMover {
  _RecordingBackend(super.inner);

  final List<String> log = [];

  /// The inner backend's mover, offered through this one and logged.
  @override
  BackendCapabilities get capabilities => _capabilities;

  late final BackendCapabilities _capabilities = BackendCapabilities(
    volumes: null,
    mover: this,
    storedBytes: null,
    conditions: inner.capabilities.conditions,
    encryption: inner.capabilities.encryption,
    otherWriters: null,
    verifier: null,
    materializer: null,
    persistence: null,
    leftovers: inner.capabilities.leftovers,
    ageStamps: inner.capabilities.ageStamps,
    clearer: inner.capabilities.clearer,
    keyLocks: null,
    storeAccess: null,
  );

  @override
  Future<void> move(String sourceKey, String destKey) {
    log.add('move $sourceKey $destKey');
    return inner.capabilities.mover!.move(sourceKey, destKey);
  }

  @override
  Future<void> write(
    String key,
    Uint8List bytes, [
    WriteOptions options = const WriteOptions(),
  ]) {
    log.add('write $key');
    return super.write(key, bytes, options);
  }

  @override
  Future<void> writeStream(
    String key,
    Stream<List<int>> byteStream, [
    WriteOptions options = const WriteOptions(),
  ]) {
    log.add('writeStream $key');
    return super.writeStream(key, byteStream, options);
  }

  @override
  Future<void> copy(String sourceKey, String destKey) {
    log.add('copy $sourceKey $destKey');
    return super.copy(sourceKey, destKey);
  }

  @override
  Future<void> delete(String key, {String? ifMatch}) {
    log.add('delete $key');
    return super.delete(key, ifMatch: ifMatch);
  }
}
