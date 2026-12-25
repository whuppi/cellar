/// The Cellar facade: open/close, buckets, config forms, lifecycle
/// eviction — pure, runs on every platform.
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart';
import 'package:test/test.dart';

import 'package:cellar/src/decorators/encrypted/format/encrypted_format.dart';
import 'package:cellar/src/rules/key_validation.dart' show encryptedStateKey;
import 'package:cellar/testing.dart' show MemoryPartStore;

import '../harness/fake_encryptor.dart';
import '../harness/fake_time.dart';
import '../harness/in_memory_backend.dart';
import '../harness/part_stacks.dart';

void runCellarBattery() {
  _facade();
  _bucketConfig();
  _lifecycleConfig();
  _lifecycleEviction();
  _encryptedClear();
  _clearWindow();
}

/// Test helper: construct + open an in-memory Cellar in one await.
Future<Cellar> _build({
  Map<String, StorageBackend>? backends,
  String defaultBucket = 'default',
  String? keyPrefix,
  Map<String, Lifecycle>? lifecycles,
}) async {
  final cellar = Cellar.withBackends(
    backends ?? {'default': InMemoryBackend()},
    defaultBucket: defaultBucket,
    keyPrefix: keyPrefix,
    lifecycles: lifecycles,
  );
  await cellar.open();
  return cellar;
}

void _facade() {
  group('Cellar', () {
    test('refuses both conditions at once and writes nothing', () async {
      final cellar = await _build();
      await expectLater(
        cellar.write(
          'a',
          Uint8List.fromList([1]),
          ifAbsent: true,
          ifMatch: 'x-y',
        ),
        throwsArgumentError,
      );
      await expectLater(
        cellar.writeStream(
          'a',
          Stream.value(Uint8List.fromList([1])),
          ifAbsent: true,
          ifMatch: 'x-y',
        ),
        throwsArgumentError,
      );
      expect(await cellar.head('a'), isNull);
    });

    group('introspection', () {
      test('bucketNames lists every bucket', () async {
        final cellar = await _build(
          backends: {'main': InMemoryBackend(), 'cache': InMemoryBackend()},
          defaultBucket: 'main',
        );
        expect(cellar.bucketNames.toSet(), {'main', 'cache'});
      });

      test('defaultBucket is what was passed', () async {
        final cellar = await _build(
          backends: {'a': InMemoryBackend(), 'b': InMemoryBackend()},
          defaultBucket: 'b',
        );
        expect(cellar.defaultBucket, 'b');
      });

      test('keyPrefix is null when unset', () async {
        final cellar = await _build();
        expect(cellar.keyPrefix, isNull);
      });

      test('keyPrefix is what was passed', () async {
        final cellar = await _build(keyPrefix: 'user/u1');
        expect(cellar.keyPrefix, 'user/u1');
      });
    });

    group('bucket routing', () {
      late InMemoryBackend mainB;
      late InMemoryBackend cacheB;
      late Cellar cellar;
      setUp(() async {
        mainB = InMemoryBackend();
        cacheB = InMemoryBackend();
        cellar = await _build(
          backends: {'main': mainB, 'cache': cacheB},
          defaultBucket: 'main',
        );
      });

      test('write without bucket goes to defaultBucket', () async {
        await cellar.write('k', Uint8List.fromList([1]));
        expect(await mainB.exists('k'), isTrue);
        expect(await cacheB.exists('k'), isFalse);
      });

      test('write with bucket goes to that bucket', () async {
        await cellar.write('k', Uint8List.fromList([2]), bucket: 'cache');
        expect(await mainB.exists('k'), isFalse);
        expect(await cacheB.exists('k'), isTrue);
      });

      test('read with bucket reads from that bucket', () async {
        await cellar.write('k', Uint8List.fromList([3]), bucket: 'cache');
        final out = await cellar.read('k', bucket: 'cache');
        expect(out, Uint8List.fromList([3]));
      });

      test('reading from the wrong bucket misses', () async {
        await cellar.write('k', Uint8List.fromList([4]), bucket: 'cache');
        expect(
          () => cellar.read('k'), // default bucket is 'main'
          throwsA(isA<ObjectNotFoundError>()),
        );
      });

      test('unknown bucket throws ArgumentError', () async {
        expect(
          () => cellar.write('k', Uint8List.fromList([1]), bucket: 'missing'),
          throwsArgumentError,
        );
      });
    });

    group('keyPrefix tenant isolation', () {
      test('two Cellars with different keyPrefix see different data', () async {
        final shared = InMemoryBackend();
        final alice = await _build(
          backends: {'main': shared},
          defaultBucket: 'main',
          keyPrefix: 'user/alice',
        );
        final bob = await _build(
          backends: {'main': shared},
          defaultBucket: 'main',
          keyPrefix: 'user/bob',
        );
        await alice.write('notes/draft', Uint8List.fromList([1]));
        await bob.write('notes/draft', Uint8List.fromList([2]));

        expect(await alice.read('notes/draft'), Uint8List.fromList([1]));
        expect(await bob.read('notes/draft'), Uint8List.fromList([2]));
        // The shared backend has both keys with the prefixed names.
        expect(shared.sizeOf('user/alice/notes/draft'), isNotNull);
        expect(shared.sizeOf('user/bob/notes/draft'), isNotNull);
      });

      test('keyPrefix applies inside every bucket', () async {
        final mainB = InMemoryBackend();
        final cacheB = InMemoryBackend();
        final cellar = await _build(
          backends: {'main': mainB, 'cache': cacheB},
          defaultBucket: 'main',
          keyPrefix: 'user/alice',
        );
        await cellar.write('a', Uint8List.fromList([1]));
        await cellar.write('b', Uint8List.fromList([2]), bucket: 'cache');

        expect(await mainB.exists('user/alice/a'), isTrue);
        expect(await cacheB.exists('user/alice/b'), isTrue);
      });
    });

    group('list + listKeys honor keyPrefix and bucket', () {
      late InMemoryBackend mainB;
      late Cellar alice;
      setUp(() async {
        mainB = InMemoryBackend();
        alice = await _build(
          backends: {'main': mainB},
          defaultBucket: 'main',
          keyPrefix: 'user/alice',
        );
        await alice.write('photos/a', Uint8List(1));
        await alice.write('photos/b', Uint8List(1));

        // Bob writes to the same backend; he must NOT show up in alice's list.
        final bob = await _build(
          backends: {'main': mainB},
          defaultBucket: 'main',
          keyPrefix: 'user/bob',
        );
        await bob.write('photos/c', Uint8List(1));
      });

      test('list returns only this tenants keys', () async {
        final results = await alice.list('photos/');
        // The tenant prefix exists at rest but must not leak into results
        // — a listed key round-trips into read() unchanged.
        expect(results.length, 2);
        for (final info in results) {
          expect(info.key, startsWith('photos/'));
          expect(info.key, isNot(contains('user/alice')));
        }
      });

      test('listKeys returns only this tenants keys', () async {
        final keys = await alice.listKeys('photos/');
        expect(keys.length, 2);
      });
    });

    group('cross-bucket operations', () {
      late InMemoryBackend mainB;
      late InMemoryBackend cacheB;
      late Cellar cellar;
      setUp(() async {
        mainB = InMemoryBackend();
        cacheB = InMemoryBackend();
        cellar = await _build(
          backends: {'main': mainB, 'cache': cacheB},
          defaultBucket: 'main',
        );
      });

      test('copy with toBucket duplicates bytes', () async {
        await cellar.write(
          'thumb/x',
          Uint8List.fromList([7, 8, 9]),
          bucket: 'cache',
        );
        await cellar.copy(
          'thumb/x',
          'final/x',
          bucket: 'cache',
          toBucket: 'main',
        );
        expect(await cellar.read('final/x'), Uint8List.fromList([7, 8, 9]));
        // Source still exists.
        expect(await cellar.exists('thumb/x', bucket: 'cache'), isTrue);
      });

      test('move with toBucket copies then deletes source', () async {
        await cellar.write(
          'thumb/x',
          Uint8List.fromList([1, 2]),
          bucket: 'cache',
        );
        await cellar.move(
          'thumb/x',
          'final/x',
          bucket: 'cache',
          toBucket: 'main',
        );
        expect(await cellar.exists('thumb/x', bucket: 'cache'), isFalse);
        expect(await cellar.read('final/x'), Uint8List.fromList([1, 2]));
      });

      test(
        'move with toBucket onto the same bucket and key keeps it',
        () async {
          await cellar.write(
            'a',
            Uint8List.fromList([5]),
            contentType: 'image/png',
            metadata: {'k': 'v'},
          );
          await cellar.move('a', 'a', bucket: 'main', toBucket: 'main');
          expect(await cellar.read('a'), Uint8List.fromList([5]));
          final info = await cellar.head('a');
          expect(info!.contentType, 'image/png');
          expect(info.metadata['k'], 'v');
        },
      );

      test('move with toBucket of a missing key onto itself throws', () {
        expect(
          cellar.move('a', 'a', bucket: 'main', toBucket: 'main'),
          throwsA(isA<ObjectNotFoundError>()),
        );
      });

      test('move with toBucket to another key of the bucket moves', () async {
        await cellar.write('a', Uint8List.fromList([5]));
        await cellar.move('a', 'b', bucket: 'main', toBucket: 'main');
        expect(await cellar.exists('a'), isFalse);
        expect(await cellar.read('b'), Uint8List.fromList([5]));
      });

      test('the same key in another bucket is a real move', () async {
        await cellar.write('a', Uint8List.fromList([5]));
        await cellar.move('a', 'a', bucket: 'main', toBucket: 'cache');
        expect(await cellar.exists('a'), isFalse);
        expect(
          await cellar.read('a', bucket: 'cache'),
          Uint8List.fromList([5]),
        );
      });

      test('cross-bucket operations preserve metadata', () async {
        await cellar.write(
          'src',
          Uint8List.fromList([1]),
          contentType: 'image/png',
          metadata: {'k': 'v'},
          bucket: 'cache',
        );
        await cellar.copy('src', 'dst', bucket: 'cache', toBucket: 'main');
        final info = await cellar.head('dst');
        expect(info!.contentType, 'image/png');
        expect(info.metadata['k'], 'v');
      });
    });

    group('clearBucket + moveBucket', () {
      test('clearBucket clears a bucket entirely (cross-tenant)', () async {
        final shared = InMemoryBackend();
        final alice = await _build(
          backends: {'cache': shared},
          defaultBucket: 'cache',
          keyPrefix: 'user/alice',
        );
        final bob = await _build(
          backends: {'cache': shared},
          defaultBucket: 'cache',
          keyPrefix: 'user/bob',
        );
        await alice.write('thumb/a', Uint8List(1));
        await bob.write('thumb/b', Uint8List(1));
        expect(shared.sizeOf('user/alice/thumb/a'), isNotNull);
        expect(shared.sizeOf('user/bob/thumb/b'), isNotNull);

        await alice.clearBucket('cache');
        // Bob's key is gone too — clear ignores keyPrefix.
        expect(shared.sizeOf('user/alice/thumb/a'), isNull);
        expect(shared.sizeOf('user/bob/thumb/b'), isNull);
      });

      test('deletePrefix honors keyPrefix (per-tenant cleanup)', () async {
        final shared = InMemoryBackend();
        final alice = await _build(
          backends: {'cache': shared},
          defaultBucket: 'cache',
          keyPrefix: 'user/alice',
        );
        final bob = await _build(
          backends: {'cache': shared},
          defaultBucket: 'cache',
          keyPrefix: 'user/bob',
        );
        await alice.write('thumb/a', Uint8List(1));
        await bob.write('thumb/b', Uint8List(1));

        await alice.deletePrefix('');
        // Alice's data is gone, Bob's remains.
        expect(await alice.exists('thumb/a'), isFalse);
        expect(await bob.exists('thumb/b'), isTrue);
      });

      test('moveBucket migrates every key', () async {
        final src = InMemoryBackend();
        final dst = InMemoryBackend();
        final cellar = await _build(
          backends: {'src': src, 'dst': dst},
          defaultBucket: 'src',
        );
        await cellar.write('a', Uint8List.fromList([1]), bucket: 'src');
        await cellar.write('b', Uint8List.fromList([2]), bucket: 'src');

        await cellar.moveBucket(fromBucket: 'src', toBucket: 'dst');
        expect(src.sizeOf('a'), isNull);
        expect(src.sizeOf('b'), isNull);
        expect(dst.sizeOf('a'), isNotNull);
        expect(dst.sizeOf('b'), isNotNull);
        expect(await cellar.read('a', bucket: 'dst'), Uint8List.fromList([1]));
        expect(await cellar.read('b', bucket: 'dst'), Uint8List.fromList([2]));
      });

      test('moveBucket onto the same bucket is refused', () async {
        final backend = InMemoryBackend();
        final cellar = await _build(
          backends: {'main': backend},
          defaultBucket: 'main',
        );
        await cellar.write('a', Uint8List.fromList([1]));

        await expectLater(
          cellar.moveBucket(fromBucket: 'main', toBucket: 'main'),
          throwsA(isA<ArgumentError>()),
        );
        expect(await cellar.read('a'), Uint8List.fromList([1]));
      });

      test('moveBucket with filter migrates only matching keys', () async {
        final src = InMemoryBackend();
        final dst = InMemoryBackend();
        final cellar = await _build(
          backends: {'src': src, 'dst': dst},
          defaultBucket: 'src',
        );
        await cellar.write('img/a', Uint8List.fromList([1]), bucket: 'src');
        await cellar.write('img/b', Uint8List.fromList([2]), bucket: 'src');
        await cellar.write('audio/c', Uint8List.fromList([3]), bucket: 'src');

        await cellar.moveBucket(
          fromBucket: 'src',
          toBucket: 'dst',
          filter: (key) => key.startsWith('img/'),
        );
        expect(await cellar.exists('img/a', bucket: 'src'), isFalse);
        expect(await cellar.exists('img/b', bucket: 'src'), isFalse);
        expect(await cellar.exists('audio/c', bucket: 'src'), isTrue);
        expect(dst.sizeOf('img/a'), isNotNull);
        expect(dst.sizeOf('img/b'), isNotNull);
        expect(dst.sizeOf('audio/c'), isNull);
      });

      group('under a key prefix', () {
        late InMemoryBackend src;
        late InMemoryBackend dst;
        late Cellar cellar;
        setUp(() async {
          src = InMemoryBackend();
          dst = InMemoryBackend();
          cellar = await _build(
            backends: {'one': src, 'two': dst},
            defaultBucket: 'one',
            keyPrefix: 'u',
          );
          await cellar.write('x', Uint8List.fromList([1]), bucket: 'one');
          await cellar.write('u/x', Uint8List.fromList([2]), bucket: 'one');
        });

        test('moveBucket moves each key the caller wrote, whatever it '
            'starts with', () async {
          await cellar.moveBucket(fromBucket: 'one', toBucket: 'two');
          expect(await cellar.read('x', bucket: 'two'), [1]);
          expect(await cellar.read('u/x', bucket: 'two'), [2]);
          expect(await cellar.listKeys('', bucket: 'one'), isEmpty);
          expect(src.sizeOf('u/x'), isNull);
          expect(src.sizeOf('u/u/x'), isNull);
          expect(dst.sizeOf('u/x'), isNotNull);
          expect(dst.sizeOf('u/u/x'), isNotNull);
        });

        test('the filter receives the key the caller wrote', () async {
          final seen = <String>[];
          await cellar.moveBucket(
            fromBucket: 'one',
            toBucket: 'two',
            filter: (key) {
              seen.add(key);
              return true;
            },
          );
          expect(seen, unorderedEquals(['x', 'u/x']));
        });

        test('a filter that refuses a key leaves it, and only it, in the '
            'source', () async {
          await cellar.moveBucket(
            fromBucket: 'one',
            toBucket: 'two',
            filter: (key) => key == 'u/x',
          );
          expect(await cellar.read('x', bucket: 'one'), [1]);
          expect(await cellar.exists('u/x', bucket: 'one'), isFalse);
          expect(await cellar.read('u/x', bucket: 'two'), [2]);
          expect(await cellar.exists('x', bucket: 'two'), isFalse);
        });
      });

      test('moveBucket walks the bucket in pages, never with list, and moves '
          'every object once', () async {
        final src = ListCountingMemory();
        final dst = InMemoryBackend();
        final cellar = await _build(
          backends: {'src': src, 'dst': dst},
          defaultBucket: 'src',
        );
        const count = 250;
        for (var i = 0; i < count; i++) {
          await cellar.write(
            'k/${i % 7}/n$i',
            Uint8List.fromList([i % 256, i ~/ 256]),
            bucket: 'src',
            metadata: {'i': '$i'},
          );
        }

        await cellar.moveBucket(fromBucket: 'src', toBucket: 'dst');

        expect(src.listCalls, 0, reason: 'list reads every object whole');
        expect(src.listPageCalls, greaterThan(2), reason: 'several pages');
        for (var i = 0; i < count; i++) {
          final key = 'k/${i % 7}/n$i';
          expect(src.sizeOf(key), isNull, reason: 'moved out: $key');
          expect(dst.sizeOf(key), isNotNull, reason: 'moved in: $key');
          expect(await cellar.read(key, bucket: 'dst'), [i % 256, i ~/ 256]);
          expect((await cellar.head(key, bucket: 'dst'))!.metadata, {
            'i': '$i',
          });
        }
      });
    });

    group('within-bucket copy / move via the facade', () {
      late InMemoryBackend backend;
      late Cellar cellar;
      setUp(() async {
        backend = InMemoryBackend();
        cellar = await _build(
          backends: {'main': backend},
          defaultBucket: 'main',
          keyPrefix: 'user/alice',
        );
      });

      test('copy duplicates within the bucket + honors keyPrefix', () async {
        await cellar.write('photos/sunset', Uint8List.fromList([1, 2, 3]));
        await cellar.copy('photos/sunset', 'photos/sunset.bak');

        expect(
          await cellar.read('photos/sunset'),
          Uint8List.fromList([1, 2, 3]),
        );
        expect(
          await cellar.read('photos/sunset.bak'),
          Uint8List.fromList([1, 2, 3]),
        );
        // Both keys land under the keyPrefix on the underlying backend.
        expect(await backend.exists('user/alice/photos/sunset'), isTrue);
        expect(await backend.exists('user/alice/photos/sunset.bak'), isTrue);
      });

      test('copy preserves contentType + metadata', () async {
        await cellar.write(
          'a',
          Uint8List.fromList([1]),
          contentType: 'image/png',
          metadata: {'k': 'v'},
        );
        await cellar.copy('a', 'b');
        final info = await cellar.head('b');
        expect(info!.contentType, 'image/png');
        expect(info.metadata['k'], 'v');
      });

      test('move copies then deletes source', () async {
        await cellar.write('src', Uint8List.fromList([42]));
        await cellar.move('src', 'dst');
        expect(await cellar.exists('src'), isFalse);
        expect(await cellar.read('dst'), Uint8List.fromList([42]));
      });

      test('move onto its own key keeps the object', () async {
        await cellar.write(
          'a',
          Uint8List.fromList([42]),
          contentType: 'image/png',
          metadata: {'k': 'v'},
        );
        await cellar.move('a', 'a');
        expect(await cellar.exists('a'), isTrue);
        expect(await cellar.read('a'), Uint8List.fromList([42]));
        final info = await cellar.head('a');
        expect(info!.contentType, 'image/png');
        expect(info.metadata['k'], 'v');
      });

      test('move of a missing key onto itself throws ObjectNotFoundError', () {
        expect(cellar.move('a', 'a'), throwsA(isA<ObjectNotFoundError>()));
      });

      test('copy onto its own key keeps the object', () async {
        await cellar.write('a', Uint8List.fromList([42]));
        await cellar.copy('a', 'a');
        expect(await cellar.read('a'), Uint8List.fromList([42]));
      });

      test('move without toBucket stays in the bucket', () async {
        await cellar.write('src', Uint8List.fromList([1]));
        // `bucket:` names the bucket of both keys until `toBucket:` is given.
        await cellar.move('src', 'dst', bucket: 'main');
        expect(await cellar.exists('src'), isFalse);
        expect(await cellar.exists('dst'), isTrue);
      });
    });

    group('replaceMetadata via the facade', () {
      late InMemoryBackend backend;
      late Cellar cellar;
      setUp(() async {
        backend = InMemoryBackend();
        cellar = await _build(
          backends: {'main': backend},
          defaultBucket: 'main',
          keyPrefix: 'user/alice',
        );
      });

      test('rewrites contentType + metadata without touching body', () async {
        final body = Uint8List.fromList([1, 2, 3]);
        await cellar.write(
          'doc',
          body,
          contentType: 'text/plain',
          metadata: {'v': '1'},
        );
        await cellar.replaceMetadata(
          'doc',
          contentType: 'application/json',
          metadata: {'v': '2', 'edited': '2026-01-01'},
        );
        // Body unchanged.
        expect(await cellar.read('doc'), body);
        // Metadata replaced (not merged).
        final info = await cellar.head('doc');
        expect(info!.contentType, 'application/json');
        expect(info.metadata['v'], '2');
        expect(info.metadata['edited'], '2026-01-01');
      });

      test('replaceMetadata routes through the bucket + keyPrefix', () async {
        await cellar.write('a', Uint8List.fromList([1]));
        await cellar.replaceMetadata(
          'a',
          contentType: 'image/png',
          metadata: const {},
        );
        // The backend received the prefixed key.
        final info = await backend.head('user/alice/a');
        expect(info!.contentType, 'image/png');
      });
    });

    group('a backend that offers neither handles nor a verifier', () {
      Future<Cellar> bare() async {
        final cellar = await _build(
          backends: {'main': InMemoryBackend()},
          defaultBucket: 'main',
        );
        addTearDown(cellar.dispose);
        await cellar.write('k', Uint8List.fromList([1, 2, 3]));
        return cellar;
      }

      TypeMatcher<CapabilityMissingError> missing(String capability) =>
          isA<CapabilityMissingError>()
              .having((e) => e.capability, 'capability', capability)
              .having((e) => e.backend, 'backend', 'InMemoryBackend');

      test('materialize throws CapabilityMissingError and changes '
          'nothing', () async {
        final cellar = await bare();

        await expectLater(
          () => cellar.materialize('k'),
          throwsA(missing('materializer')),
        );

        expect(await cellar.read('k'), [1, 2, 3]);
      });

      test(
        'verify throws CapabilityMissingError and changes nothing',
        () async {
          final cellar = await bare();

          await expectLater(
            () => cellar.verify('k'),
            throwsA(
              missing('verifier')
                  .having((e) => e.needed, 'needed', contains('"main"')),
            ),
          );

          expect(await cellar.read('k'), [1, 2, 3]);
        },
      );
    });

    group('CapabilityMissingError is a mistake of the calling code', () {
      test('it is an Error and not a StorageError, so '
          'on StorageError does not catch it', () async {
        final cellar = await _build(
          backends: {'main': InMemoryBackend(conditions: false)},
          defaultBucket: 'main',
        );
        addTearDown(cellar.dispose);

        Object? caught;
        try {
          try {
            await cellar.write('k', Uint8List.fromList([1]), ifAbsent: true);
          } on StorageError catch (_) {
            fail('on StorageError caught it');
          }
        } on Object catch (error) {
          caught = error;
        }

        expect(caught, isA<CapabilityMissingError>());
        expect(caught, isA<Error>());
        expect(caught, isNot(isA<StorageError>()));
        expect(await cellar.exists('k'), isFalse);
      });

      test('under a keyPrefix it names the key the caller used', () async {
        final cellar = await _build(
          backends: {'main': InMemoryBackend(conditions: false)},
          defaultBucket: 'main',
          keyPrefix: 'user/u1',
        );
        addTearDown(cellar.dispose);

        await expectLater(
          () => cellar.write('k', Uint8List.fromList([1]), ifAbsent: true),
          throwsA(
            isA<CapabilityMissingError>()
                .having((e) => e.key, 'key', 'k')
                .having((e) => e.capability, 'capability', 'conditions'),
          ),
        );
      });
    });

    group('storedBytes with a prefix', () {
      Future<void> fill(Cellar cellar) async {
        await cellar.write('a/x', Uint8List(10));
        await cellar.write('a/y', Uint8List(20));
        await cellar.write('b/z', Uint8List(40));
      }

      test('over an unencrypted, unchunked bucket it is the sum of the plain '
          'sizes of list(prefix)', () async {
        final cellar = await _build();
        addTearDown(cellar.dispose);
        await fill(cellar);

        for (final prefix in ['a/', 'b/', 'a/x', 'c/']) {
          final plain = [
            for (final info in await cellar.list(prefix)) info.size,
          ].fold<int>(0, (a, b) => a + b);
          expect(
            await cellar.storedBytes(prefix: prefix),
            plain,
            reason: prefix,
          );
        }
        expect(await cellar.storedBytes(prefix: 'a/'), 30);
      });

      test('over an encrypted bucket it is the sum of the entries stored '
          'bytes, and larger than the plain sum', () async {
        final cellar = Cellar.withBackends({
          'main': EncryptedBackend(
            inner: InMemoryBackend(),
            encryptor: FakeEncryptor(),
            keyResolver: const FixedKeyResolver('test-key'),
            encryptByDefault: true,
          ),
        }, defaultBucket: 'main');
        await cellar.open();
        addTearDown(cellar.dispose);
        await fill(cellar);

        final page = await cellar.listPage('a/', limit: 100);
        final stored = page.entries.fold<int>(0, (a, e) => a + e.storedBytes);
        final plain = [for (final info in await cellar.list('a/')) info.size]
            .fold<int>(0, (a, b) => a + b);

        expect(await cellar.storedBytes(prefix: 'a/'), stored);
        expect(stored, greaterThan(plain));
        expect(plain, 30);
      });

      test('an empty prefix walks, and equals storedBytes() on a bucket '
          'nothing else writes', () async {
        final cellar = await _build();
        addTearDown(cellar.dispose);
        await fill(cellar);

        expect(await cellar.storedBytes(prefix: ''), 70);
        expect(
          await cellar.storedBytes(prefix: ''),
          await cellar.storedBytes(),
        );
      });

      test('an invalid prefix throws as list does', () async {
        final cellar = await _build();
        addTearDown(cellar.dispose);

        await expectLater(
          cellar.storedBytes(prefix: '/lead'),
          throwsA(isA<InvalidKeyError>()),
        );
        await expectLater(
          cellar.list('/lead'),
          throwsA(isA<InvalidKeyError>()),
        );
      });
    });

    group('construction validation', () {
      test('withBackends rejects empty backend map', () {
        expect(
          () => Cellar.withBackends(const {}, defaultBucket: 'x'),
          throwsArgumentError,
        );
      });

      test('withBackends rejects unknown defaultBucket', () {
        expect(
          () => Cellar.withBackends({
            'main': InMemoryBackend(),
          }, defaultBucket: 'cache'),
          throwsArgumentError,
        );
      });
    });

    group('writeStream onProgress', () {
      test('facade forwards progress from a part-store stack', () async {
        final cellar = Cellar.withBackends({
          'default': partStoreBackend(),
        }, defaultBucket: 'default');
        await cellar.open();
        final calls = <int>[];
        final payload = List<int>.generate(300, (i) => i & 0xFF);
        await cellar.writeStream(
          'big',
          Stream<List<int>>.fromIterable([
            payload.sublist(0, 120),
            payload.sublist(120),
          ]),
          onProgress: (written, total) {
            calls.add(written);
            expect(total, isNull, reason: 'stream totals are unknown');
          },
        );
        expect(calls, isNotEmpty);
        expect(calls.last, payload.length);
        expect(await cellar.read('big'), payload);
      });
    });

    group('open', () {
      test('concurrent open() calls share a single build', () async {
        // clearOnOpen gives open() an observable side effect: exactly one
        // deletePrefix('') per real build. Unguarded concurrent opens
        // would both pass the _opened check and clear (and build) twice.
        final counting = _DeleteCountingBackend(InMemoryBackend());
        final cellar = Cellar.withBackends(
          {'scratch': counting},
          defaultBucket: 'scratch',
          lifecycles: {'scratch': const Lifecycle(clearOnOpen: true)},
        );
        await Future.wait([cellar.open(), cellar.open(), cellar.open()]);
        expect(counting.deletePrefixCalls, 1);
        expect(cellar.isOpen, isTrue);
      });

      test('open() after close throws StateError', () async {
        final cellar = await _build();
        await cellar.dispose();
        expect(cellar.open, throwsStateError);
      });

      test('withBackends: an open that fails in the clear of a later bucket '
          'rethrows that error, leaves no runner behind and no backend of '
          'the caller disposed, and open can be called again', () async {
        final first = InMemoryBackend();
        for (var i = 0; i < 3; i++) {
          await first.write('k$i', Uint8List(10));
        }
        await runFakeTime((time) async {
          final second = _ClearFailsBackend(InMemoryBackend());
          final cellar = Cellar.withBackends(
            {'cache': first, 'scratch': second},
            defaultBucket: 'cache',
            lifecycles: {
              'cache': const Lifecycle(
                maxBytes: 10,
                runInterval: Duration(milliseconds: 20),
              ),
              'scratch': const Lifecycle.scratch(),
            },
          );

          Object? failure;
          try {
            await cellar.open();
          } on Object catch (error) {
            failure = error;
          }
          expect(
            failure,
            isA<StateError>().having(
              (e) => e.message,
              'message',
              'the clear failed',
            ),
          );
          expect(time.pendingTimers, isEmpty, reason: 'no runner left behind');
          // A runner left running would evict the first bucket down to 10.
          await time.elapse(const Duration(days: 60));
          expect(first.totalBytes, 30);
          expect(cellar.isOpen, isFalse);
          await first.write('still-mine', Uint8List(1));

          second.failing = false;
          await cellar.open();
          expect(cellar.isOpen, isTrue);
          await cellar.runLifecycle(bucket: 'cache');
          expect(await cellar.listKeys(''), ['still-mine']);
          await cellar.dispose();
          expect(time.pendingTimers, isEmpty);
        });
      });
    });

    group('close', () {
      test('close on a Cellar without lifecycle is a no-op', () async {
        final cellar = await _build();
        await cellar.dispose();
      });

      test('close does NOT dispose caller-provided backends', () async {
        // Ownership rule: withBackends backends belong to the caller.
        final mine = InMemoryBackend();
        final cellar = await _build(backends: {'default': mine});
        await cellar.dispose();
        await mine.write('still-mine', Uint8List.fromList([1]));
        expect(await mine.exists('still-mine'), isTrue);
      });

      test('close stops the lifecycle runner', () async {
        final cellar = await _build(
          backends: {'cache': InMemoryBackend()},
          defaultBucket: 'cache',
          lifecycles: {
            'cache': const Lifecycle(
              maxBytes: 1024,
              runInterval: Duration(milliseconds: 100),
            ),
          },
        );
        await cellar.dispose();
        // A disposed cellar refuses a pass, bucket or no bucket.
        await expectLater(cellar.runLifecycle(), throwsA(isA<StateError>()));
      });
    });
  });
}

/// Counts deletePrefix calls — the observable side effect of a clearOnOpen
/// build, used to prove concurrent open() shares one build.
class _DeleteCountingBackend extends ForwardingBackend {
  _DeleteCountingBackend(super.inner);

  int deletePrefixCalls = 0;

  @override
  Future<void> deletePrefix(String prefix) {
    deletePrefixCalls++;
    return super.deletePrefix(prefix);
  }
}

/// A backend whose clear throws while [failing] is set.
class _ClearFailsBackend extends ForwardingBackend {
  _ClearFailsBackend(super.inner);

  bool failing = true;

  @override
  Future<void> deletePrefix(String prefix) {
    if (failing) throw StateError('the clear failed');
    return super.deletePrefix(prefix);
  }
}

void _bucketConfig() {
  group('BucketConfig', () {
    test('default constructor produces no lifecycle', () {
      const cfg = BucketConfig();
      expect(cfg.lifecycle, isNull);
    });

    test('accepts a lifecycle', () {
      const cfg = BucketConfig(lifecycle: Lifecycle.cache(maxBytes: 100));
      expect(cfg.lifecycle, isNotNull);
      expect(cfg.lifecycle!.maxBytes, 100);
    });
  });

  group('defaultBucketName', () {
    test('is "default"', () {
      expect(defaultBucketName, 'default');
    });
  });

  // Bucket-name rules are enforced at Cellar construction time.
  // Cellar.withBackends is the cheapest surface to exercise them.
  group('bucket name validation', () {
    test('accepts valid lowercase + digits + underscores', () {
      expect(
        () => Cellar.withBackends({
          'main': InMemoryBackend(),
          'image_cache': InMemoryBackend(),
          'cache_v2': InMemoryBackend(),
          'a': InMemoryBackend(),
        }, defaultBucket: 'main'),
        returnsNormally,
      );
    });

    test('rejects empty name', () {
      expect(
        () => Cellar.withBackends({'': InMemoryBackend()}, defaultBucket: ''),
        throwsArgumentError,
      );
    });

    test('rejects uppercase', () {
      expect(
        () => Cellar.withBackends({
          'Main': InMemoryBackend(),
        }, defaultBucket: 'Main'),
        throwsArgumentError,
      );
    });

    test('rejects leading digit', () {
      expect(
        () => Cellar.withBackends({
          '1main': InMemoryBackend(),
        }, defaultBucket: '1main'),
        throwsArgumentError,
      );
    });

    test('rejects leading underscore', () {
      expect(
        () => Cellar.withBackends({
          '_main': InMemoryBackend(),
        }, defaultBucket: '_main'),
        throwsArgumentError,
      );
    });

    test('rejects hyphen', () {
      expect(
        () => Cellar.withBackends({
          'image-cache': InMemoryBackend(),
        }, defaultBucket: 'image-cache'),
        throwsArgumentError,
      );
    });

    test('rejects space', () {
      expect(
        () => Cellar.withBackends({
          'image cache': InMemoryBackend(),
        }, defaultBucket: 'image cache'),
        throwsArgumentError,
      );
    });

    test('rejects reserved "system_*" prefix', () {
      expect(
        () => Cellar.withBackends({
          'system_internal': InMemoryBackend(),
        }, defaultBucket: 'system_internal'),
        throwsArgumentError,
      );
    });
  });
}

void _lifecycleConfig() {
  group('Lifecycle', () {
    test('default constructor — no rules', () {
      const l = Lifecycle();
      expect(l.maxBytes, isNull);
      expect(l.maxAge, isNull);
      expect(l.clearOnOpen, isFalse);
      expect(l.purgeable, isFalse);
      expect(l.runInterval, const Duration(hours: 1));
      expect(l.hasRules, isFalse);
    });

    test('hasRules: true when any rule is set', () {
      expect(const Lifecycle(maxBytes: 1).hasRules, isTrue);
      expect(const Lifecycle(maxAge: Duration(seconds: 1)).hasRules, isTrue);
      expect(const Lifecycle(clearOnOpen: true).hasRules, isTrue);
    });

    group('Lifecycle.cache factory', () {
      test('purgeable defaults to true', () {
        const l = Lifecycle.cache();
        expect(l.purgeable, isTrue);
        expect(l.clearOnOpen, isFalse);
      });

      test('honors maxBytes / maxAge / runInterval / purgeable: false', () {
        const l = Lifecycle.cache(
          maxBytes: 100,
          maxAge: Duration(days: 7),
          runInterval: Duration(minutes: 30),
          purgeable: false,
        );
        expect(l.maxBytes, 100);
        expect(l.maxAge, const Duration(days: 7));
        expect(l.runInterval, const Duration(minutes: 30));
        expect(l.purgeable, isFalse);
        expect(l.clearOnOpen, isFalse);
      });

      test('hasRules false with no maxBytes / maxAge', () {
        const l = Lifecycle.cache();
        expect(l.hasRules, isFalse);
      });
    });

    group('Lifecycle.scratch factory', () {
      test('clearOnOpen is true', () {
        const l = Lifecycle.scratch();
        expect(l.clearOnOpen, isTrue);
        expect(l.hasRules, isTrue);
      });

      test('purgeable defaults to true; can be overridden', () {
        const a = Lifecycle.scratch();
        expect(a.purgeable, isTrue);
        const b = Lifecycle.scratch(purgeable: false);
        expect(b.purgeable, isFalse);
      });

      test('no maxBytes or maxAge', () {
        const l = Lifecycle.scratch();
        expect(l.maxBytes, isNull);
        expect(l.maxAge, isNull);
      });
    });
  });
}

void _lifecycleEviction() {
  group('Lifecycle rules', () {
    group('maxBytes eviction', () {
      test('evicts oldest items until under cap', () async {
        final backend = InMemoryBackend();
        final cellar = Cellar.withBackends(
          {'cache': backend},
          defaultBucket: 'cache',
          lifecycles: {'cache': const Lifecycle(maxBytes: 100)},
        );
        await cellar.open();

        // Write 5 items × 50 bytes = 250 bytes total. Max is 100 → 3 must evict.
        for (var i = 0; i < 5; i++) {
          await cellar.write('item-$i', Uint8List(50));
          // Stagger ages so eviction is deterministic.
          backend.setLastModified('item-$i', DateTime.utc(2026, 1, 1, 0, 0, i));
        }
        expect(backend.totalBytes, 250);

        await cellar.runLifecycle();

        // Oldest items (0, 1, 2) should be evicted; (3, 4) survive at 100 bytes.
        expect(backend.totalBytes, lessThanOrEqualTo(100));
        expect(await cellar.exists('item-3'), isTrue);
        expect(await cellar.exists('item-4'), isTrue);
        expect(await cellar.exists('item-0'), isFalse);

        await cellar.dispose();
      });

      test('no eviction when under cap', () async {
        final backend = InMemoryBackend();
        final cellar = Cellar.withBackends(
          {'cache': backend},
          defaultBucket: 'cache',
          lifecycles: {'cache': const Lifecycle(maxBytes: 1000)},
        );
        await cellar.open();

        await cellar.write('a', Uint8List(50));
        await cellar.runLifecycle();

        expect(await cellar.exists('a'), isTrue);
        await cellar.dispose();
      });
    });

    group('maxAge eviction', () {
      test('evicts items older than maxAge', () async {
        final backend = InMemoryBackend();
        final cellar = Cellar.withBackends(
          {'cache': backend},
          defaultBucket: 'cache',
          lifecycles: {'cache': const Lifecycle(maxAge: Duration(days: 7))},
        );
        await cellar.open();

        await cellar.write('old', Uint8List(1));
        await cellar.write('new', Uint8List(1));

        // Force one item to be 30 days old, the other to be fresh.
        final now = DateTime.now().toUtc();
        backend.setLastModified('old', now.subtract(const Duration(days: 30)));
        backend.setLastModified('new', now);

        // The first run of a bucket saves its stamp and ages nothing by it.
        await cellar.runLifecycle();
        expect(await cellar.exists('old'), isTrue, reason: 'no stamp yet');
        await cellar.dispose();

        // The next run ages against the stamp that first run saved (P1).
        final next = Cellar.withBackends(
          {'cache': backend},
          defaultBucket: 'cache',
          lifecycles: {'cache': const Lifecycle(maxAge: Duration(days: 7))},
        );
        await next.open();
        await next.runLifecycle();

        expect(await next.exists('old'), isFalse);
        expect(await next.exists('new'), isTrue);

        await next.dispose();
      });

      test('no eviction when all items younger than maxAge', () async {
        final backend = InMemoryBackend();
        final cellar = Cellar.withBackends(
          {'cache': backend},
          defaultBucket: 'cache',
          lifecycles: {'cache': const Lifecycle(maxAge: Duration(days: 7))},
        );
        await cellar.open();

        await cellar.write('a', Uint8List(1));
        await cellar.write('b', Uint8List(1));
        await cellar.runLifecycle();

        expect(await cellar.exists('a'), isTrue);
        expect(await cellar.exists('b'), isTrue);

        await cellar.dispose();
      });
    });

    group('clearOnOpen', () {
      test('clears the bucket during cellar.open()', () async {
        final backend = InMemoryBackend();
        // Pre-populate the backend before opening the Cellar.
        await backend.write('leftover', Uint8List(1));
        expect(backend.sizeOf('leftover'), isNotNull);

        final cellar = Cellar.withBackends(
          {'scratch': backend},
          defaultBucket: 'scratch',
          lifecycles: {'scratch': const Lifecycle(clearOnOpen: true)},
        );
        // open() runs clearOnOpen before any user calls land.
        await cellar.open();

        expect(backend.sizeOf('leftover'), isNull);

        await cellar.dispose();
      });
    });

    group('multiple buckets', () {
      test('only buckets with rules are evaluated', () async {
        final cacheB = InMemoryBackend();
        final mainB = InMemoryBackend();
        final cellar = Cellar.withBackends(
          {'cache': cacheB, 'main': mainB},
          defaultBucket: 'main',
          lifecycles: {
            // Only 'cache' has a lifecycle.
            'cache': const Lifecycle(maxBytes: 50),
          },
        );
        await cellar.open();

        await cellar.write('a', Uint8List(100), bucket: 'cache');
        await cellar.write('b', Uint8List(100), bucket: 'main');

        await cellar.runLifecycle();

        // Cache was over cap → evicted. Main has no rules → untouched.
        expect(cacheB.sizeOf('a'), isNull);
        expect(mainB.sizeOf('b'), isNotNull);

        await cellar.dispose();
      });
    });

    group('runLifecycle on a cellar with no rules', () {
      test('is a safe no-op', () async {
        final cellar = Cellar.withBackends({
          'main': InMemoryBackend(),
        }, defaultBucket: 'main');
        await cellar.open();

        await cellar.runLifecycle(); // does not throw

        await cellar.dispose();
      });
    });
  });

  group('lifecycle eviction', () {
    Uint8List sized(int n) => Uint8List.fromList(List<int>.filled(n, 7));

    test('age eviction removes only objects older than maxAge', () async {
      final backing = InMemoryBackend();
      final cellar = Cellar.withBackends(
        {'cache': backing},
        defaultBucket: 'cache',
        lifecycles: {
          'cache': const Lifecycle(
            maxAge: Duration(days: 7),
            runInterval: Duration(days: 1),
          ),
        },
      );
      await cellar.open();

      await cellar.write('old', sized(10));
      await cellar.write('fresh', sized(10));
      // Back-date one object past the cutoff — no real waits, no fake
      // sleeps; the runner compares against lastModified.
      backing.setLastModified(
        'old',
        DateTime.now().toUtc().subtract(const Duration(days: 8)),
      );

      // The first run saves its stamp; the next run ages against it (P1).
      await cellar.runLifecycle();
      expect(await cellar.exists('old'), isTrue, reason: 'no stamp yet');
      await cellar.dispose();

      final next = Cellar.withBackends(
        {'cache': backing},
        defaultBucket: 'cache',
        lifecycles: {
          'cache': const Lifecycle(
            maxAge: Duration(days: 7),
            runInterval: Duration(days: 1),
          ),
        },
      );
      await next.open();
      await next.runLifecycle();
      expect(await next.exists('old'), isFalse);
      expect(await next.exists('fresh'), isTrue);
      await next.dispose();
    });

    test('size eviction removes oldest first until under the cap', () async {
      final backing = InMemoryBackend();
      final cellar = Cellar.withBackends(
        {'cache': backing},
        defaultBucket: 'cache',
        lifecycles: {
          'cache': const Lifecycle(
            maxBytes: 25,
            runInterval: Duration(days: 1),
          ),
        },
      );
      await cellar.open();

      await cellar.write('a', sized(10));
      await cellar.write('b', sized(10));
      await cellar.write('c', sized(10));
      backing.setLastModified('a', DateTime.utc(2020));
      backing.setLastModified('b', DateTime.utc(2021));
      backing.setLastModified('c', DateTime.utc(2022));

      await cellar.runLifecycle();
      // 30 bytes > 25 → evict 'a' (oldest) → 20 ≤ 25, stop.
      expect(await cellar.exists('a'), isFalse);
      expect(await cellar.exists('b'), isTrue);
      expect(await cellar.exists('c'), isTrue);
    });

    test('a stuck victim is skipped, reported, and does not shield newer '
        'objects from the cap', () async {
      final backing = _StickyKeyBackend(InMemoryBackend(), stuckKey: 'b');
      final errors = <(String, String?, Object)>[];
      final cellar = Cellar.withBackends(
        {'cache': backing},
        defaultBucket: 'cache',
        lifecycles: {
          'cache': const Lifecycle(maxBytes: 5, runInterval: Duration(days: 1)),
        },
        onEvictionError: (bucket, key, error) =>
            errors.add((bucket, key, error)),
      );
      await cellar.open();

      await cellar.write('a', sized(10));
      await cellar.write('b', sized(10));
      await cellar.write('c', sized(10));
      backing.setLastModified2('a', DateTime.utc(2020));
      backing.setLastModified2('b', DateTime.utc(2021));
      backing.setLastModified2('c', DateTime.utc(2022));

      await cellar.runLifecycle();
      // Cap 5 needs everything gone; 'b' refuses. Without skip-and-
      // continue, the old break-on-failure left 'c' untouched too.
      expect(await cellar.exists('a'), isFalse);
      expect(await cellar.exists('b'), isTrue);
      expect(await cellar.exists('c'), isFalse);

      expect(errors, hasLength(1));
      expect(errors.single.$1, 'cache');
      expect(errors.single.$2, 'b');
    });
  });
}

/// Refuses to delete one specific key — models a held/locked object.
class _StickyKeyBackend extends ForwardingBackend {
  _StickyKeyBackend(InMemoryBackend super.inner, {required this.stuckKey});

  final String stuckKey;

  /// Forwarded test hook (the scope wraps this backend, hiding the
  /// in-memory helper's own).
  void setLastModified2(String key, DateTime when) =>
      (inner as InMemoryBackend).setLastModified(key, when);

  @override
  Future<void> delete(String key, {String? ifMatch}) {
    if (key == stuckKey) throw StateError('object is held');
    return super.delete(key, ifMatch: ifMatch);
  }
}

/// An in-memory backend that counts how it was listed.
class ListCountingMemory extends InMemoryBackend {
  int listCalls = 0;
  int listPageCalls = 0;

  @override
  Future<ListPage> listPage(
    String prefix, {
    String? cursor,
    required int limit,
    bool withInfo = false,
  }) {
    listPageCalls++;
    return super.listPage(
      prefix,
      cursor: cursor,
      limit: limit,
      withInfo: withInfo,
    );
  }
}

/// `clearBucket` on an encrypted bucket goes through the encryption layer, so
/// the mark of the store stays. The store is over an in-memory backend: the
/// mark's logic is the same on every store.
void _encryptedClear() {
  test('clearBucket on an encrypted bucket keeps the encryption mark: a store '
      'written by this build is born 2', () async {
    final inner = InMemoryBackend();
    Cellar open() => Cellar.withBackends(
      {'main': inner},
      defaultBucket: 'main',
      encryption: CellarEncryption(
        encryptor: FakeEncryptor(),
        keyResolver: const FixedKeyResolver('k'),
      ),
    );
    final first = open();
    await first.open();
    await first.write('a', Uint8List.fromList([1]));
    await first.clearBucket('main');
    await first.write('b', Uint8List.fromList([2]));
    await first.dispose();

    expect((await readEncryptedFormatMark(inner)).born, 2);
  });

  test(
    'a fresh store through Cellar is born 2 after open, after a first write, '
    'and after a reopen',
    () async {
      final inner = InMemoryBackend();
      Cellar open() => Cellar.withBackends(
        {'main': inner},
        defaultBucket: 'main',
        encryption: CellarEncryption(
          encryptor: FakeEncryptor(),
          keyResolver: const FixedKeyResolver('k'),
        ),
      );
      final first = open();
      await first.open();
      expect(
        (await readEncryptedFormatMark(inner)).born,
        2,
        reason: 'after open',
      );
      await first.write('a', Uint8List.fromList([1]));
      expect(
        (await readEncryptedFormatMark(inner)).born,
        2,
        reason: 'after a write',
      );
      await first.dispose();

      final again = open();
      await again.open();
      expect(
        (await readEncryptedFormatMark(inner)).born,
        2,
        reason: 'after a reopen',
      );
      await again.dispose();
    },
  );
}

/// A store whose next write of the encryption mark fails once it is armed, as a
/// store that loses its write does. It offers the capabilities of its inner
/// backend, so a layer above it takes that backend's clearer.
final class _FailsMarkWrite extends ForwardingBackend {
  _FailsMarkWrite(super.inner);

  bool armed = false;

  @override
  BackendCapabilities get capabilities => inner.capabilities;

  @override
  Future<void> write(
    String key,
    Uint8List bytes, [
    WriteOptions options = const WriteOptions(),
  ]) async {
    if (armed && key == encryptedStateKey) {
      armed = false;
      throw WriteError(key, cause: 'injected: the mark write fails');
    }
    return inner.write(key, bytes, options);
  }
}

/// Clears an encrypted store whose mark write-back fails, reopens it, and
/// records what the store reads back as: its born format, and two objects of a
/// caller's written after the clear.
void _clearWindow() {
  final plain = Uint8List.fromList([7, 8, 9, 10]);
  for (final path in ['clearer', 'deletePrefix']) {
    // The inner store, the handle that arms the failing write, and the raw
    // store under it. The clearer path needs an inner store that has a clearer;
    // the delete path's inner store has none, so the clear falls back to a
    // prefix delete through the layer.
    ({StorageBackend layer, void Function() arm, StorageBackend raw}) window() {
      if (path == 'clearer') {
        final raw = PartStoreBackend(store: MemoryPartStore());
        final layer = _FailsMarkWrite(raw);
        return (layer: layer, arm: () => layer.armed = true, raw: raw);
      }
      final raw = InMemoryBackend();
      final layer = _FailsMarkWrite(raw);
      return (layer: layer, arm: () => layer.armed = true, raw: raw);
    }

    Cellar open(StorageBackend inner) => Cellar.withBackends(
      {'main': inner},
      defaultBucket: 'main',
      encryption: CellarEncryption(
        encryptor: FakeEncryptor(),
        keyResolver: const FixedKeyResolver('k'),
      ),
    );

    test('$path: a store cleared with its mark write lost is born 2 on reopen, '
        'and a caller object written after reopen reads as stored', () async {
      final w = window();
      final first = open(w.layer);
      await first.open();
      await first.write('a', plain);
      w.arm();
      await first.clearBucket('main');
      await first.dispose();
      expect((await readEncryptedFormatMark(w.raw)).present, isFalse);

      final again = open(w.layer);
      await again.open();
      expect((await readEncryptedFormatMark(w.raw)).born, 2);
      await again.write(
        'p',
        plain,
        encrypt: false,
        metadata: {'encrypted': 'true'},
      );
      expect(await again.read('p'), plain);
      expect((await again.head('p'))!.encrypted, isFalse);
      await again.dispose();
    });

    test('$path: objects written after the lost write-back, then a reopen, '
        'leave the store born 2', () async {
      final w = window();
      final first = open(w.layer);
      await first.open();
      await first.write('a', plain);
      w.arm();
      await first.clearBucket('main');
      await first.write('q', plain);
      await first.dispose();

      final again = open(w.layer);
      await again.open();
      expect((await readEncryptedFormatMark(w.raw)).born, 2);
      await again.dispose();
    });

    test('$path: a plain object with the bare encrypted name, put in the store '
        'raw during the window, reads as stored', () async {
      final w = window();
      final first = open(w.layer);
      await first.open();
      await first.write('a', plain);
      w.arm();
      await first.clearBucket('main');
      await first.dispose();
      await w.raw.write(
        'r',
        plain,
        const WriteOptions(metadata: {'encrypted': 'true'}),
      );

      final again = open(w.layer);
      await again.open();
      expect(await again.read('r'), plain);
      await again.dispose();
    });
  }
}
