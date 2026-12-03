import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:cellar/cellar.dart';
import 'package:cellar/cellar_lowlevel.dart';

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

/// What a key may and may not be, whatever the stack: the rules of the key
/// namespace through the `Cellar` facade over the backend [create] builds.
///
/// Platform-blind, so every runner calls it with the stacks it can build.
/// [databaseFiles] says the stack hosts database files.
void runKeyNamespaceBattery(
  String name,
  StorageBackend Function() create, {
  bool databaseFiles = false,
}) {
  group('Key namespace over $name', () {
    late StorageBackend backend;
    late StorageBackend other;
    late Cellar cellar;

    setUp(() async {
      backend = create();
      other = create();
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
              expect(await backend.list(''), isEmpty);
            });

            test('is refused as the destination of copy and move', () async {
              await cellar.write('src', _bytes);
              await expectLater(cellar.copy('src', key), throwsA(refused));
              await expectLater(cellar.move('src', key), throwsA(refused));
              expect(await cellar.read('src'), _bytes);
              expect(await cellar.exists(key), isFalse);
            });

            test('is refused by updateMetadata and patchMetadata', () async {
              await expectLater(
                cellar.updateMetadata(key, metadata: {'k': 'v'}),
                throwsA(refused),
              );
              await expectLater(
                cellar.patchMetadata(key, set: {'k': 'v'}),
                throwsA(refused),
              );
            });

            test(
              'is refused as the destination of a cross-bucket call',
              () async {
                await cellar.write('src', _bytes);
                await expectLater(
                  cellar.copyAcrossBuckets(
                    fromBucket: 'main',
                    fromKey: 'src',
                    toBucket: 'other',
                    toKey: key,
                  ),
                  throwsA(refused),
                );
                await expectLater(
                  cellar.moveAcrossBuckets(
                    fromBucket: 'main',
                    fromKey: 'src',
                    toBucket: 'other',
                    toKey: key,
                  ),
                  throwsA(refused),
                );
                expect(await cellar.read('src'), _bytes);
                expect(await other.list(''), isEmpty);
              },
            );

            test('is refused by databaseFile', () async {
              await expectLater(cellar.databaseFile(key), throwsA(refused));
            });
          });
        }
      }

      test(
        'is refused as the destination of copyPrefixAcrossBuckets',
        () async {
          await cellar.write('src/ok', _bytes);
          await expectLater(
            cellar.copyPrefixAcrossBuckets(
              fromBucket: 'main',
              fromPrefix: 'src/',
              toBucket: 'other',
              toPrefix: 'dst/x.meta.json/',
            ),
            throwsA(isA<InvalidKeyError>()),
          );
          expect(await other.list(''), isEmpty);
        },
      );

      test('is refused as the destination of copyToScope and '
          'copyDatabaseFileToScope', () async {
        final scope = StorageScope(backend);
        final target = StorageScope(other);
        await scope.write('src', _bytes);
        await expectLater(
          () => scope.copyToScope('src', target, 'x.meta.json'),
          throwsA(isA<InvalidKeyError>()),
        );
        await expectLater(
          () => scope.copyDatabaseFileToScope('src', target, 'x.meta.json'),
          throwsA(isA<InvalidKeyError>()),
        );
        expect(await other.list(''), isEmpty);
      });

      if (databaseFiles) {
        test('is refused when a database file is copied onto it', () async {
          final scope = StorageScope(backend);
          final target = StorageScope(other);
          await scope.databaseFile('db/a.db');
          await expectLater(
            () =>
                scope.copyDatabaseFileToScope('db/a.db', target, 'x.meta.json'),
            throwsA(isA<InvalidKeyError>()),
          );
        });
      }

      test('still reads, heads, exists and deletes when an object is stored '
          'under it', () async {
        for (final key in [for (final k in _reservedShapes.values) ...k]) {
          await backend.write(key, _bytes);
          expect(await cellar.exists(key), isTrue, reason: key);
          expect(await cellar.read(key), _bytes, reason: key);
          expect(await cellar.head(key), isNotNull, reason: key);
          expect(await cellar.readRange(key, start: 1, length: 1), [
            2,
          ], reason: key);
          await cellar.delete(key);
          expect(await cellar.exists(key), isFalse, reason: key);
        }
        await cellar.deletePrefix('p/');
        await cellar.listKeys('');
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
          {'main': create(), 'other': create()},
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
              c.copyAcrossBuckets(
                fromBucket: 'main',
                fromKey: 'a/x',
                toBucket: 'other',
                toKey: 'a/x',
              ),
              throwsA(conflict('a/x', 'a')),
            );
            await expectLater(
              c.moveAcrossBuckets(
                fromBucket: 'main',
                fromKey: 'a/x',
                toBucket: 'other',
                toKey: 'a/x',
              ),
              throwsA(conflict('a/x', 'a')),
            );
            await expectLater(
              c.moveBucket(fromBucket: 'main', toBucket: 'other'),
              throwsA(isA<KeyConflictError>()),
            );
            expect(await c.read('a/x'), _bytes);
            expect(await c.listKeys('', bucket: 'other'), ['a']);
          });

          test('is refused for the key of a database file', () async {
            await c.write('a', _bytes);
            await c.write('d/x', _bytes);
            if (databaseFiles) {
              await expectLater(
                c.databaseFile('a/db'),
                throwsA(conflict('a/db', 'a')),
              );
              await expectLater(
                c.databaseFile('d'),
                throwsA(conflict('d', 'd/x')),
              );
            }
            expect(await c.listKeys(''), unorderedEquals(['a', 'd/x']));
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
