import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart';
import 'package:cellar/src/decorators/chunked_upgrade/chunked_backend_upgrade.dart'
    show chunkedBackendUpgradeDrained;
import 'package:cellar/src/decorators/encrypted/sealed/seal_constants.dart'
    show sealTagLength;
import 'package:cellar/src/rules/reserved_metadata.dart' show metaSeal;
import 'package:cellar/src/testing/conditions/conditions_observed.dart'
    show announcedSoFar;
import 'package:test/test.dart';

import '../harness/in_memory_backend.dart';
import '../harness/test_encryption.dart';
import '../harness/timeouts.dart';
import 'chunk_drain_race_battery.dart'
    show WalkCount, WalkingStore, keysOf, walkGateKey, writeOldTwoChunks;

/// A bare store under test, and every file it keeps, or null when it has no
/// files to look at.
typedef BareStore = ({
  StorageBackend backend,
  Future<List<String>> Function()? files,
});

Uint8List _bytes(String text) => Uint8List.fromList(utf8.encode(text));

Matcher _noEncryption(String key) => isA<CapabilityMissingError>()
    .having((e) => e.capability, 'capability', 'encryption')
    .having((e) => e.key, 'key', key);

Matcher _noKey(String key) =>
    isA<EncryptionKeyMissingError>().having((e) => e.key, 'key', key);

/// A wrapping key that [testEncryption] does not have.
final WrappingKeys _anotherKey = WrappingKeys.single(
  WrappingKey('another', Uint8List.fromList(List.filled(32, 9))),
);

/// The wrapping key of a test at every storage key but [refused].
WrappingKeys _keysBut(String refused) =>
    TestWrappingKeys()..missing.add(refused);

/// The encryption of an object is kept or refused, never lost, over the bare
/// store [create] builds: a write that asks for it on a stack with no
/// encryption layer, and a copy or a move of an encrypted object between
/// buckets. No caller that asked for an encrypted object gets a plain one.
void runEncryptionAskedBattery(String label, BareStore Function() create) {
  group('encryption asked for: $label', () {
    final built = <StorageBackend>[];

    BareStore bare() {
      final store = create();
      built.add(store.backend);
      return store;
    }

    /// The encryption layer over [inner] for [bucket] of a cellar.
    EncryptedBackend layer(
      StorageBackend inner, {
      String bucket = 'a',
      bool byDefault = false,
      WrappingKeys? keys,
    }) {
      final encrypted = encryptedOver(
        inner,
        bucket: bucket,
        encryption: testEncryption(wrappingKeys: keys),
        mode: byDefault ? EncryptionMode.byDefault : EncryptionMode.onRequest,
      );
      built.add(encrypted);
      return encrypted;
    }

    tearDown(() async {
      for (final backend in built.reversed) {
        await backend.dispose();
      }
      built.clear();
    });

    group('a write with encrypt: true and no encryption layer', () {
      final writes =
          <String, Future<void> Function(StorageBackend, Stream<List<int>>)>{
            'write': (store, _) => store.write(
              'k',
              _bytes('secret'),
              const WriteOptions(encrypt: true),
            ),
            'writeStream': (store, body) =>
                store.writeStream('k', body, const WriteOptions(encrypt: true)),
          };

      for (final MapEntry(key: name, value: write) in writes.entries) {
        test('$name stores nothing at a key that is free', () async {
          final store = bare();
          await store.backend.write('other', _bytes('x'));
          final before = await store.files?.call();
          var read = false;
          final body = Stream<List<int>>.multi((listener) {
            read = true;
            listener.add(_bytes('secret'));
            unawaited(listener.close());
          });

          await expectLater(
            write(store.backend, body),
            throwsA(_noEncryption('k')),
          );

          expect(await store.backend.exists('k'), isFalse);
          expect(read, isFalse, reason: 'no byte was asked for');
          expect(await store.files?.call(), before, reason: 'no file was made');
        }, timeout: t(15));

        test('$name leaves the object that is there as it was', () async {
          final store = bare();
          await store.backend.write('k', _bytes('old'));
          final etag = (await store.backend.head('k'))!.etag;

          await expectLater(
            write(store.backend, Stream.value(_bytes('secret'))),
            throwsA(_noEncryption('k')),
          );

          expect(await store.backend.read('k'), _bytes('old'));
          expect((await store.backend.head('k'))!.etag, etag);
        }, timeout: t(15));
      }

      test('is refused through a cellar, naming the key as the caller wrote '
          'it', () async {
        final store = bare();
        final cellar = Cellar.withBackends(
          {'a': store.backend},
          defaultBucket: 'a',
          keyPrefix: 'u',
        );
        await cellar.open();
        addTearDown(cellar.dispose);

        await expectLater(
          cellar.write('k', _bytes('secret'), encrypt: true),
          throwsA(_noEncryption('k')),
        );
        await expectLater(
          cellar.writeStream(
            'k',
            Stream.value(_bytes('secret')),
            encrypt: true,
          ),
          throwsA(_noEncryption('k')),
        );

        expect(await cellar.exists('k'), isFalse);
      }, timeout: t(15));

      test('a write that asks for no encryption, or says nothing, is stored '
          'as before', () async {
        final store = bare().backend;
        await store.write('n', _bytes('n'));
        await store.write('f', _bytes('f'), const WriteOptions(encrypt: false));
        expect(await store.read('n'), _bytes('n'));
        expect(await store.read('f'), _bytes('f'));
      }, timeout: t(15));
    });

    test('capabilities.encryption is the layer\'s, through every wrapper that '
        'passes writes on', () async {
      final store = bare().backend;
      final encrypted = layer(store);
      expect(store.capabilities.encryption, isFalse);
      expect(encrypted.capabilities.encryption, isTrue);
      for (final (inner, offered) in [(store, false), (encrypted, true)]) {
        final forwarding = ForwardingBackend(inner);
        final upgrade = ChunkedBackendUpgrade(
          oldStore: InMemoryBackend(),
          current: inner,
        );
        built.addAll([forwarding, upgrade]);
        expect(forwarding.capabilities.encryption, offered);
        expect(upgrade.capabilities.encryption, offered);
      }
    }, timeout: t(15));

    test('with the layer, every write, copy and move with encrypt: true is '
        'stored encrypted', () async {
      final store = bare().backend;
      final encrypted = layer(store);
      const asked = WriteOptions(encrypt: true);
      await encrypted.write('w', _bytes('secret'), asked);
      await encrypted.writeStream('s', Stream.value(_bytes('secret')), asked);
      await encrypted.copy('w', 'c');
      await encrypted.capabilities.mover!.move('s', 'm');

      for (final key in ['w', 'c', 'm']) {
        expect((await encrypted.head(key))!.encrypted, isTrue, reason: key);
        expect(await encrypted.read(key), _bytes('secret'), reason: key);
        expect(await store.read(key), isNot(_bytes('secret')), reason: key);
      }
    }, timeout: t(15));

    group('between two buckets', () {
      /// Every call that carries `p/s` from bucket `a` to bucket `b`, and
      /// whether it is a move.
      final carries =
          <String, ({bool moves, Future<void> Function(Cellar) run})>{
            'copy': (
              moves: false,
              run: (c) => c.copy('p/s', 'p/s', toBucket: 'b'),
            ),
            'move': (
              moves: true,
              run: (c) => c.move('p/s', 'p/s', toBucket: 'b'),
            ),
            'copyPrefix': (
              moves: false,
              run: (c) => c.copyPrefix('p/', 'p/', toBucket: 'b'),
            ),
            'movePrefix': (
              moves: true,
              run: (c) => c.movePrefix('p/', 'p/', toBucket: 'b'),
            ),
            'moveBucket': (
              moves: true,
              run: (c) => c.moveBucket(fromBucket: 'a', toBucket: 'b'),
            ),
          };

      Future<Cellar> open(StorageBackend a, StorageBackend b) async {
        final cellar = Cellar.withBackends({
          'a': a,
          'b': b,
        }, defaultBucket: 'a');
        await cellar.open();
        addTearDown(cellar.dispose);
        return cellar;
      }

      for (final MapEntry(key: name, value: carry) in carries.entries) {
        for (final byDefault in [false, true]) {
          test('$name keeps an encrypted object encrypted, into a layer that '
              'encrypts ${byDefault ? 'by default' : 'on request'}', () async {
            final source = bare().backend;
            final target = bare().backend;
            final cellar = await open(
              layer(source),
              layer(
                target,
                bucket: 'b',
                byDefault: byDefault,
                keys: _anotherKey,
              ),
            );
            await cellar.write(
              'p/s',
              _bytes('secret'),
              encrypt: true,
              contentType: 'c/t',
              metadata: {'m': '1'},
            );
            final before = (await cellar.head('p/s'))!;
            expect(before.encrypted, isTrue);

            await carry.run(cellar);

            final landed = (await cellar.head('p/s', bucket: 'b'))!;
            expect(landed.encrypted, isTrue);
            expect(landed.contentType, 'c/t');
            expect(landed.metadata, {'m': '1'});
            expect(await target.read('p/s'), isNot(_bytes('secret')));
            expect(await cellar.read('p/s', bucket: 'b'), _bytes('secret'));
            expect(await cellar.exists('p/s'), !carry.moves);
            if (carry.moves) expect(landed.agedFrom, before.agedFrom);
          }, timeout: t(15));
        }

        test('$name of an encrypted object into a bucket with no layer is '
            'refused, and the source stays whole', () async {
          final target = bare().backend;
          final cellar = await open(layer(bare().backend), target);
          await cellar.write('p/s', _bytes('secret'), encrypt: true);
          final etag = (await cellar.head('p/s'))!.etag;

          await expectLater(carry.run(cellar), throwsA(_noEncryption('p/s')));

          expect(await target.exists('p/s'), isFalse);
          expect((await cellar.head('p/s'))!.etag, etag);
          expect(await cellar.read('p/s'), _bytes('secret'));
        }, timeout: t(15));

        test('$name of an encrypted object to a key with no encryption key is '
            'refused, and the source stays whole', () async {
          final target = bare().backend;
          final cellar = await open(
            layer(bare().backend),
            layer(target, bucket: 'b', keys: _keysBut('p/s')),
          );
          await cellar.write('p/s', _bytes('secret'), encrypt: true);
          final etag = (await cellar.head('p/s'))!.etag;

          await expectLater(carry.run(cellar), throwsA(_noKey('p/s')));

          expect(await target.exists('p/s'), isFalse);
          expect((await cellar.head('p/s'))!.etag, etag);
        }, timeout: t(15));

        test('$name of a plain object lets the destination decide', () async {
          for (final (byDefault, encrypted) in [
            (true, true),
            (false, false),
            (null, false),
          ]) {
            final target = bare().backend;
            final cellar = await open(
              layer(bare().backend),
              byDefault == null
                  ? target
                  : layer(target, bucket: 'b', byDefault: byDefault),
            );
            await cellar.write('p/s', _bytes('open'), encrypt: false);

            await carry.run(cellar);

            final landed = (await cellar.head('p/s', bucket: 'b'))!;
            expect(landed.encrypted, encrypted, reason: '$byDefault');
            expect(await cellar.read('p/s', bucket: 'b'), _bytes('open'));
          }
        }, timeout: t(15));
      }

      for (final name in ['movePrefix', 'moveBucket']) {
        test('$name stops at the first object it cannot carry', () async {
          final target = bare().backend;
          final cellar = await open(layer(bare().backend), target);
          await cellar.write('p/1', _bytes('one'));
          await cellar.write('p/2', _bytes('two'), encrypt: true);
          await cellar.write('p/3', _bytes('three'));
          final heard = <CellarChange>[];
          final subscription = cellar.changes.listen(heard.add);
          addTearDown(subscription.cancel);

          await expectLater(
            carries[name]!.run(cellar),
            throwsA(_noEncryption('p/2')),
          );
          final announced = await announcedSoFar(cellar, heard);
          expect(
            announced.any((c) => c.touches('p/1', bucket: 'b')),
            isTrue,
            reason: 'p/1 was moved before the call failed',
          );

          expect(await cellar.read('p/1', bucket: 'b'), _bytes('one'));
          expect(await cellar.exists('p/1'), isFalse);
          expect(await cellar.read('p/2'), _bytes('two'));
          expect(await cellar.read('p/3'), _bytes('three'));
          expect(await target.exists('p/2'), isFalse);
          expect(await target.exists('p/3'), isFalse);
        }, timeout: t(15));
      }
    });

    group('what a refused transfer announces', () {
      Future<(Cellar, List<CellarChange>)> open(
        StorageBackend a,
        StorageBackend b,
      ) async {
        final cellar = Cellar.withBackends({
          'a': a,
          'b': b,
        }, defaultBucket: 'a');
        await cellar.open();
        addTearDown(cellar.dispose);
        return (cellar, <CellarChange>[]);
      }

      final bulk = <String, Future<void> Function(Cellar)>{
        'copyPrefix': (c) => c.copyPrefix('p/', 'p/', toBucket: 'b'),
        'movePrefix': (c) => c.movePrefix('p/', 'p/', toBucket: 'b'),
        'moveBucket': (c) => c.moveBucket(fromBucket: 'a', toBucket: 'b'),
      };
      final every = <String, Future<void> Function(Cellar)>{
        'copy': (c) => c.copy('p/5', 'p/5', toBucket: 'b'),
        'move': (c) => c.move('p/5', 'p/5', toBucket: 'b'),
        ...bulk,
      };

      for (final hasLayer in [false, true]) {
        final why = hasLayer
            ? 'its wrapping keys have none'
            : 'it has no layer';
        StorageBackend destination() => hasLayer
            ? layer(bare().backend, bucket: 'b', keys: _keysBut('p/5'))
            : bare().backend;
        final refusal = hasLayer ? _noKey('p/5') : _noEncryption('p/5');

        for (final MapEntry(key: name, value: run) in bulk.entries) {
          test('$name that ends at its fifth object, since $why, announces the '
              'four before it', () async {
            final (cellar, heard) = await open(
              layer(bare().backend),
              destination(),
            );
            for (var i = 1; i <= 5; i++) {
              await cellar.write('p/$i', _bytes('$i'), encrypt: i == 5);
            }
            final subscription = cellar.changes.listen(heard.add);
            addTearDown(subscription.cancel);

            await expectLater(run(cellar), throwsA(refusal));

            final announced = await announcedSoFar(cellar, heard);
            for (var i = 1; i <= 4; i++) {
              expect(await cellar.exists('p/$i', bucket: 'b'), isTrue);
              expect(
                announced.where((c) => c.touches('p/$i', bucket: 'b')),
                hasLength(1),
                reason: 'p/$i was stored before the call failed',
              );
            }
            expect(await cellar.exists('p/5', bucket: 'b'), isFalse);
            expect(await cellar.read('p/5'), _bytes('5'));
          }, timeout: t(15));
        }

        for (final MapEntry(key: name, value: run) in every.entries) {
          test('$name that is refused at its first object, since $why, '
              'announces nothing', () async {
            final (cellar, heard) = await open(
              layer(bare().backend),
              destination(),
            );
            await cellar.write('p/5', _bytes('5'), encrypt: true);
            final subscription = cellar.changes.listen(heard.add);
            addTearDown(subscription.cancel);

            await expectLater(run(cellar), throwsA(refusal));

            expect(await announcedSoFar(cellar, heard), isEmpty);
          }, timeout: t(15));
        }
      }

      for (final moves in [false, true]) {
        final name = moves ? 'movePrefix' : 'copyPrefix';
        test('$name inside one bucket that ends at a fifth key with no '
            'encryption key announces the four before it', () async {
          final (cellar, heard) = await open(
            layer(bare().backend, keys: _keysBut('q/5')),
            bare().backend,
          );
          for (var i = 1; i <= 5; i++) {
            await cellar.write('p/$i', _bytes('$i'), encrypt: true);
          }
          final subscription = cellar.changes.listen(heard.add);
          addTearDown(subscription.cancel);

          await expectLater(
            moves
                ? cellar.movePrefix('p/', 'q/')
                : cellar.copyPrefix('p/', 'q/'),
            throwsA(_noKey('q/5')),
          );

          final announced = await announcedSoFar(cellar, heard);
          for (var i = 1; i <= 4; i++) {
            expect(await cellar.read('q/$i'), _bytes('$i'));
            expect(
              announced.where((c) => c.touches('q/$i', bucket: 'a')),
              hasLength(1),
            );
          }
          expect(await cellar.exists('q/5'), isFalse);
          expect(await cellar.read('p/5'), _bytes('5'));
        }, timeout: t(15));
      }
    });

    for (final moves in [false, true]) {
      final name = moves ? 'move' : 'copy';
      test('$name with ifAbsent inside one bucket keeps an encrypted object '
          'encrypted', () async {
        final store = bare().backend;
        final cellar = Cellar.withBackends({
          'a': layer(store),
        }, defaultBucket: 'a');
        await cellar.open();
        addTearDown(cellar.dispose);
        await cellar.write('k', _bytes('secret'), encrypt: true);

        await (moves
            ? cellar.move('k', 'k2', ifAbsent: true)
            : cellar.copy('k', 'k2', ifAbsent: true));

        expect((await cellar.head('k2'))!.encrypted, isTrue);
        expect(await store.read('k2'), isNot(_bytes('secret')));
        expect(await cellar.read('k2'), _bytes('secret'));
        expect(await cellar.exists('k'), !moves);
      }, timeout: t(15));
    }
  });
}

/// The same refusal through `ChunkedBackendUpgrade`, while an object of the old
/// chunk layout stands at the key: the refusal comes before the layer moves
/// that object.
void runEncryptionAskedUpgradeBattery() {
  group('encryption asked for: ChunkedBackendUpgrade with an old object', () {
    for (final streamed in [false, true]) {
      test('${streamed ? 'writeStream' : 'write'} is refused, and the old '
          'object stays in the old layout', () async {
        final held = Completer<void>();
        final old = WalkingStore(WalkCount());
        await writeOldTwoChunks(old, 'k', 0);
        final current = InMemoryBackend();
        final up = runZoned(
          () => ChunkedBackendUpgrade(oldStore: old, current: current),
          zoneValues: {walkGateKey: held.future},
        );
        addTearDown(() async {
          if (!held.isCompleted) held.complete();
          await up.dispose();
          await old.dispose();
          await current.dispose();
        });
        final before = await keysOf(old);
        expect(before, isNotEmpty);

        const asked = WriteOptions(encrypt: true);
        await expectLater(
          streamed
              ? up.writeStream('k', Stream.value(_bytes('secret')), asked)
              : up.write('k', _bytes('secret'), asked),
          throwsA(_noEncryption('k')),
        );

        expect(await keysOf(old), before);
        expect(await keysOf(current), isEmpty);
        expect(await up.read('k'), [1, 2, 3, 4]);
      }, timeout: t(15));
    }

    test('over one encrypted store, a write to an object that stays in the '
        'old layout is stored encrypted', () async {
      final raw = InMemoryBackend();
      final store = encryptedOver(raw, mode: EncryptionMode.onRequest);
      // A key of the old layout's own shape: the object stays where it is.
      await writeOldTwoChunks(store, 'a__g0__c0', 0);
      final up = ChunkedBackendUpgrade(oldStore: store, current: store);
      addTearDown(() async {
        await up.dispose();
        await store.dispose();
        await raw.dispose();
      });
      await chunkedBackendUpgradeDrained(up);

      await up.write(
        'a__g0__c0',
        _bytes('secret'),
        const WriteOptions(encrypt: true),
      );

      expect(await up.read('a__g0__c0'), _bytes('secret'));
      // Every record that holds bytes of the object is sealed: an old object's
      // chunks are a few bytes each, so none holds the whole text.
      var chunks = 0;
      for (final key in await keysOf(raw)) {
        final stored = (await raw.head(key))!;
        if (!key.startsWith('a__g0__c0') || stored.size == 0) continue;
        chunks++;
        expect(stored.metadata.keys, contains(metaSeal), reason: key);
        // Longer than its content by the tag of its one chunk and of its end.
        expect(
          stored.size,
          (await store.head(key))!.size + 2 * sealTagLength,
          reason: key,
        );
      }
      expect(chunks, greaterThan(0));
    }, timeout: t(15));
  });
}
