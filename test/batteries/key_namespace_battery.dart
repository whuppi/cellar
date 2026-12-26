import 'dart:typed_data';

import 'package:cellar/src/cellar/scope_volumes.dart';
import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart';
import 'package:cellar/src/rules/key_validation.dart' show isStateKey;
import 'package:cellar/src/testing/kit/list_all.dart';
import 'package:test/test.dart';

/// The parts of a key cellar keeps for itself on the filesystem, each with
/// keys that carry it in some segment.
const Map<String, List<String>> _reservedShapes = {
  '.meta.json': ['x.meta.json', 'p/x.meta.json', 'd.meta.json/y'],
  '.cellar_write.': [
    'x.cellar_write.0123456789abcdef',
    'x.cellar_write.',
    'p/x.cellar_write.1/r',
  ],
  '.cellar_tombstone.': [
    'x.cellar_tombstone.1234',
    'x.cellar_tombstone.',
    'p/x.cellar_tombstone.1/r',
  ],
};

/// Names that only look like a reserved shape.
const List<String> _lookAlikes = [
  'meta.json',
  'x.meta.jsonl',
  'x.meta',
  'x.meta.json2',
  'cellar_write',
  'x.cellar_write',
  'x.cellar_tombstone',
  'x.cellar_writes.1',
];

final Uint8List _bytes = Uint8List.fromList([1, 2, 3]);

/// The objects of [backend] as its listing shows them, without the bucket's
/// state record, which is not an object of the caller's.
Future<List<ObjectInfo>> _objectsOf(StorageBackend backend) async => [
  for (final info in await backend.list(''))
    if (!isStateKey(info.key)) info,
];

/// What a key may and may not be, whatever the stack: the rules of the key
/// namespace through the `Cellar` facade over the backend [create] builds.
///
/// Platform-blind, so every runner calls it with the stacks it can build.
void runKeyNamespaceBattery(
  String name,
  StorageBackend Function(String bucket) create,
) {
  group('Key namespace over $name', () {
    late StorageBackend backend;
    late StorageBackend other;
    late Cellar cellar;

    setUp(() async {
      backend = create('main');
      other = create('other');
      cellar = Cellar.withBackends({
        'main': backend,
        'other': other,
      }, defaultBucket: 'main');
      await cellar.open();
    });

    group('a key with a reserved segment', () {
      Matcher refusedFor(String marker, String key) => isA<InvalidKeyError>()
          .having((e) => e.key, 'key', key)
          .having((e) => e.message, 'message', contains(marker));

      for (final shape in _reservedShapes.entries) {
        for (final key in shape.value) {
          group(key, () {
            final refused = refusedFor(shape.key, key);

            test('is refused by write and writeStream', () async {
              await expectLater(cellar.write(key, _bytes), throwsA(refused));
              await expectLater(
                cellar.writeStream(key, Stream.value(_bytes)),
                throwsA(refused),
              );
              expect(await cellar.exists(key), isFalse);
              // The bucket's state record is no object of the caller's.
              expect(
                (await backend.list('')).where((o) => !isStateKey(o.key)),
                isEmpty,
              );
            });

            test('is refused as the destination of copy and move', () async {
              await cellar.write('src', _bytes);
              await expectLater(cellar.copy('src', key), throwsA(refused));
              await expectLater(cellar.move('src', key), throwsA(refused));
              expect(await cellar.read('src'), _bytes);
              expect(await cellar.exists(key), isFalse);
            });

            test('is a key with no object for replaceMetadata and '
                'patchMetadata', () async {
              await expectLater(
                cellar.replaceMetadata(key, metadata: {'k': 'v'}),
                throwsA(isA<ObjectNotFoundError>()),
              );
              await expectLater(
                cellar.patchMetadata(key, set: {'k': 'v'}),
                throwsA(isA<ObjectNotFoundError>()),
              );
            });

            test(
              'is refused as the destination of a cross-bucket call',
              () async {
                await cellar.write('src', _bytes);
                await expectLater(
                  cellar.copy('src', key, bucket: 'main', toBucket: 'other'),
                  throwsA(refused),
                );
                await expectLater(
                  cellar.move('src', key, bucket: 'main', toBucket: 'other'),
                  throwsA(refused),
                );
                expect(await cellar.read('src'), _bytes);
                expect(await _objectsOf(other), isEmpty);
              },
            );

            test('is refused by volumes.at', () async {
              await expectLater(cellar.volumes.create(key), throwsA(refused));
            });
          });
        }
      }

      test('is refused as the destination of copyPrefix', () async {
        await cellar.write('src/ok', _bytes);
        await expectLater(
          cellar.copyPrefix(
            'src/',
            'dst/x.meta.json/',
            bucket: 'main',
            toBucket: 'other',
          ),
          throwsA(isA<InvalidKeyError>()),
        );
        expect(await _objectsOf(other), isEmpty);
      });

      test('is refused as the destination of copyToScope and '
          'copyVolumeToScope', () async {
        final scope = StorageScope(backend);
        final target = StorageScope(other);
        await scope.write('src', _bytes);
        await expectLater(
          () => scope.copyToScope('src', target, 'x.meta.json'),
          throwsA(isA<InvalidKeyError>()),
        );
        await expectLater(
          () => scope.copyVolumeToScope('src', target, 'x.meta.json'),
          throwsA(isA<InvalidKeyError>()),
        );
        expect(await _objectsOf(other), isEmpty);
      });

      group('over one reserved key', () {
        const key = 'p/x.meta.json';
        final refused = isA<InvalidKeyError>().having(
          (e) => e.message,
          'message',
          contains('x.meta.json'),
        );

        // Each closure is async, so a refusal made before the call returns is a
        // failed future, as it is for the calls that refuse later.
        final ops = <String, Future<Object?> Function()>{
          'write': () async => cellar.write(key, _bytes),
          'copy to': () async => cellar.copy('src', key),
          'move to': () async => cellar.move('src', key),
          'volumes.create': () async => cellar.volumes.create(key),
        };
        for (final op in ops.entries) {
          test('${op.key} refuses the key', () async {
            await expectLater(op.value(), throwsA(refused));
          });
        }

        // An object an earlier build stored under the key must be reachable, so
        // these calls answer for it as for any key: here, that there is none.
        final absent = <String, Future<Object?> Function()>{
          'read': () async => cellar.read(key),
          'readStream': () async => cellar.readStream(key).drain<void>(),
          'readRange': () async => cellar.readRange(key, start: 0, length: 1),
          'copy from': () async => cellar.copy(key, 'dst/ok'),
          'move from': () async => cellar.move(key, 'dst/moved'),
          'replaceMetadata': () async =>
              cellar.replaceMetadata(key, metadata: {'k': 'v'}),
          'patchMetadata': () async =>
              cellar.patchMetadata(key, set: {'k': 'v'}),
        };
        for (final op in absent.entries) {
          test('${op.key} finds no object', () async {
            await expectLater(op.value(), throwsA(isA<ObjectNotFoundError>()));
          });
        }

        test('head, exists, delete, a listing and a prefix delete take the '
            'key', () async {
          expect(await cellar.head(key), isNull);
          expect(await cellar.exists(key), isFalse);
          await cellar.delete(key);
          expect(await cellar.listKeys(key), isEmpty);
          expect(await cellar.list('p/x.meta.json/'), isEmpty);
          await cellar.deletePrefix('p/x.meta.json/');
        });
      });
    });

    test('a name that only looks like a reserved shape is a key', () async {
      for (final key in _lookAlikes) {
        await cellar.write(key, _bytes, metadata: {'k': 'v'});
        expect(await cellar.read(key), _bytes, reason: key);
        expect((await cellar.head(key))!.metadata, {'k': 'v'}, reason: key);
        expect(await cellar.listKeys(key), [key], reason: key);
        await cellar.delete(key);
      }
    });

    group('a key that is both an object and a folder of objects', () {
      late Cellar tenant;

      setUp(() async {
        tenant = Cellar.withBackends(
          {'main': create('main'), 'other': create('other')},
          defaultBucket: 'main',
          keyPrefix: 'user/alice',
        );
        await tenant.open();
      });

      Matcher conflict(String key, String conflictsWith) =>
          isA<KeyConflictError>()
              .having((e) => e.key, 'key', key)
              .having((e) => e.conflictsWith, 'conflictsWith', conflictsWith);

      for (final facade in ['without a key prefix', 'with a key prefix']) {
        group(facade, () {
          late Cellar c;
          setUp(() => c = facade == 'with a key prefix' ? tenant : cellar);

          test('is refused by write and writeStream, naming the caller\'s '
              'keys', () async {
            await c.write('a', _bytes);
            await expectLater(
              c.write('a/x', _bytes),
              throwsA(conflict('a/x', 'a')),
            );
            await expectLater(
              c.writeStream('a/x', Stream.value(_bytes)),
              throwsA(conflict('a/x', 'a')),
            );
            await c.write('d/x', _bytes);
            await expectLater(
              c.write('d', _bytes),
              throwsA(conflict('d', 'd/x')),
            );
            expect(await c.listKeys(''), unorderedEquals(['a', 'd/x']));
          });

          test('is refused as the destination of copy and move', () async {
            await c.write('a', _bytes);
            await c.write('src', _bytes);
            await expectLater(
              c.copy('src', 'a/x'),
              throwsA(conflict('a/x', 'a')),
            );
            await expectLater(
              c.move('src', 'a/x'),
              throwsA(conflict('a/x', 'a')),
            );
            expect(await c.read('src'), _bytes);
            expect(await c.listKeys(''), unorderedEquals(['a', 'src']));
          });

          test('is refused across buckets, and the source stays', () async {
            await c.write('a', _bytes, bucket: 'other');
            await c.write('a/x', _bytes);
            await expectLater(
              c.copy('a/x', 'a/x', bucket: 'main', toBucket: 'other'),
              throwsA(conflict('a/x', 'a')),
            );
            await expectLater(
              c.move('a/x', 'a/x', bucket: 'main', toBucket: 'other'),
              throwsA(conflict('a/x', 'a')),
            );
            await expectLater(
              c.moveBucket(fromBucket: 'main', toBucket: 'other'),
              throwsA(isA<KeyConflictError>()),
            );
            expect(await c.read('a/x'), _bytes);
            expect(await c.listKeys('', bucket: 'other'), ['a']);
          });

          test('is allowed again after the object is deleted', () async {
            await c.write('a', _bytes);
            await c.delete('a');
            await c.write('a/x', _bytes);
            await c.delete('a/x');
            await c.write('a', _bytes);
            expect(await c.listKeys(''), ['a']);
          });
        });
      }
    });
  });
}
