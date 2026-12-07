import 'dart:typed_data';

import 'package:cellar/cellar_lowlevel.dart';
import 'package:test/test.dart';

import '../harness/atomic_backend.dart';
import '../harness/in_memory_backend.dart';

/// The chunked layer over a backing that can apply a whole change at once:
/// one step per object, a listing that reads no chunk, a metadata change that
/// cannot undo a write.
void runChunkedAtomicBattery() {
  group('ChunkedBackend over an atomic backing', () {
    const chunkSize = 64;
    late InMemoryBackend memory;
    late AtomicBackend backing;
    late ChunkedBackend chunked;

    setUp(() {
      memory = InMemoryBackend();
      backing = AtomicBackend(memory);
      chunked = ChunkedBackend(inner: backing, chunkSize: chunkSize);
    });

    Uint8List seq(int n, int salt) =>
        Uint8List.fromList(List.generate(n, (i) => (i + salt) % 256));

    final older = seq(chunkSize * 6, 0);
    final newer = seq(chunkSize * 3 + 8, 7);

    Future<Set<String>> recordKeys() async => {
      for (final info in await memory.list('')) info.key,
    };

    Set<String> recordsOf(String key, int generation, int chunkCount) => {
      '$key${ChunkedBackend.manifestSuffix}',
      for (var i = 0; i < chunkCount; i++)
        chunked.chunkKeyFor(key, generation, i),
    };

    Future<int> generationOf(String key) async =>
        (await chunked.manifestFor(key))!.generation;

    void forget() {
      backing.writes.clear();
      backing.deleted.clear();
      backing.heads.clear();
      backing.lists.clear();
      backing.applied.clear();
      backing.listedKeys.clear();
    }

    group('move', () {
      Future<void> moveTo(String source, String dest) =>
          chunked.capabilities.mover!.move(source, dest);
      final manifestOf = ChunkedBackend.manifestSuffix;

      test('copies the chunks one at a time, then puts the destination '
          'manifest and deletes the source in one step', () async {
        await chunked.write('k', older);
        memory.setLastModified('k$manifestOf', DateTime.utc(2020));
        final source = await generationOf('k');
        forget();

        await moveTo('k', 'm');

        final dest = await generationOf('m');
        expect(backing.writes, [
          for (var i = 0; i < 6; i++) chunked.chunkKeyFor('m', dest, i),
        ]);
        expect(backing.applied, hasLength(1));
        final step = backing.applied.single;
        expect(step.puts, ['m$manifestOf']);
        expect(step.deletes, [
          'k$manifestOf',
          for (var i = 0; i < 6; i++) chunked.chunkKeyFor('k', source, i),
        ]);
        expect(backing.deleted, isEmpty);
        expect(step.writtenAt, {'m$manifestOf': DateTime.utc(2020)});
        expect(await chunked.read('m'), older);
        expect(await recordKeys(), recordsOf('m', dest, 6));
        expect(
          (await chunked.head('m'))!.lastModified,
          DateTime.utc(2020),
          reason: 'the time the object was written',
        );
      });

      test('a replaced destination loses its old records in the same '
          'step', () async {
        await chunked.write('k', older);
        await chunked.write('m', newer);
        final source = await generationOf('k');
        final replaced = await generationOf('m');
        forget();

        await moveTo('k', 'm');

        expect(backing.applied, hasLength(1));
        expect(backing.applied.single.deletes, [
          'k$manifestOf',
          for (var i = 0; i < 6; i++) chunked.chunkKeyFor('k', source, i),
          for (var i = 0; i < 4; i++) chunked.chunkKeyFor('m', replaced, i),
        ]);
        expect(await chunked.read('m'), older);
        expect(await recordKeys(), recordsOf('m', await generationOf('m'), 6));
      });

      test('a step that fails leaves the source whole, the destination as '
          'it was, and no record of the copy', () async {
        await chunked.write('k', older);
        await chunked.write('m', newer);
        backing.failNextApply();

        await expectLater(moveTo('k', 'm'), throwsA(isA<WriteError>()));

        expect(await chunked.read('k'), older);
        expect(await chunked.read('m'), newer);
        expect(await recordKeys(), {
          ...recordsOf('k', await generationOf('k'), 6),
          ...recordsOf('m', await generationOf('m'), 4),
        });
      });

      test('the chunk records of a move that died before its step are '
          'removed by the next write of the destination', () async {
        await chunked.write('k', older);
        await chunked.write('m', newer);
        // What a process that died after copying two chunks leaves.
        await memory.write(chunked.chunkKeyFor('m', 1, 0), seq(chunkSize, 1));
        await memory.write(chunked.chunkKeyFor('m', 1, 1), seq(chunkSize, 2));

        await chunked.write('m', newer);

        expect(await recordKeys(), {
          ...recordsOf('k', await generationOf('k'), 6),
          ...recordsOf('m', await generationOf('m'), 4),
        });
      });

      test('the chunk records of a move that died before its step are '
          'removed by a delete of the destination', () async {
        await chunked.write('k', older);
        await memory.write(chunked.chunkKeyFor('m', 1, 0), seq(chunkSize, 1));

        await chunked.delete('m');

        expect(await recordKeys(), recordsOf('k', await generationOf('k'), 6));
      });
    });

    group('a step with written times', () {
      test('gives a record the time it is given, and the others the time of '
          'the step', () async {
        final before = DateTime.now().toUtc();
        await backing.applyAtomically(
          puts: {
            'a': (bytes: seq(3, 0), options: const WriteOptions()),
            'b': (bytes: seq(3, 1), options: const WriteOptions()),
          },
          deletes: const [],
          writtenAt: {'a': DateTime.utc(2020)},
        );

        expect((await memory.head('a'))!.lastModified, DateTime.utc(2020));
        expect(
          (await memory.head('b'))!.lastModified.isBefore(before),
          isFalse,
        );
      });

      test('refuses a time for a key that is not among the puts, before '
          'anything changes', () async {
        await expectLater(
          backing.applyAtomically(
            puts: {'a': (bytes: seq(3, 0), options: const WriteOptions())},
            deletes: const [],
            writtenAt: {'other': DateTime.utc(2020)},
          ),
          throwsArgumentError,
        );
        expect(await recordKeys(), isEmpty);
      });
    });

    group('write', () {
      test('puts every chunk and the manifest, and removes the old '
          'generation, in one step', () async {
        await chunked.write('k', older);
        final replaced = await generationOf('k');
        forget();

        await chunked.write('k', newer);

        final generation = await generationOf('k');
        expect(generation, isNot(replaced));
        expect(backing.applied, hasLength(1));
        final step = backing.applied.single;
        expect(step.puts, [
          for (var i = 0; i < 4; i++) chunked.chunkKeyFor('k', generation, i),
          'k${ChunkedBackend.manifestSuffix}',
        ]);
        expect(step.deletes, [
          for (var i = 0; i < 6; i++) chunked.chunkKeyFor('k', replaced, i),
        ]);
        expect(backing.writes, isEmpty);
        expect(backing.deleted, isEmpty);
        expect(await chunked.read('k'), newer);
        expect(await recordKeys(), recordsOf('k', generation, 4));
      });

      test('a failed step leaves the old object and no new record', () async {
        await chunked.write('k', older);
        backing.failNextApply();

        await expectLater(
          chunked.write('k', newer),
          throwsA(isA<WriteError>()),
        );

        expect(await chunked.read('k'), older);
        expect(await recordKeys(), recordsOf('k', await generationOf('k'), 6));
      });

      test('removes the chunks no manifest names, and only those', () async {
        await chunked.write('a__gallery', seq(200, 1));
        await memory.write('a__g0__c0', seq(chunkSize, 4));
        await memory.write('a__g3__c9', seq(chunkSize, 5));
        forget();

        await chunked.write('a', seq(10, 3));

        expect(await chunked.read('a__gallery'), seq(200, 1));
        expect(await recordKeys(), {
          ...recordsOf('a__gallery', await generationOf('a__gallery'), 4),
          ...recordsOf('a', await generationOf('a'), 1),
        });
        expect(backing.deletedPrefixes, isEmpty);
      });
    });

    group('writeStream', () {
      Stream<List<int>> pieces(Uint8List bytes) =>
          Stream.fromIterable([bytes.sublist(0, 90), bytes.sublist(90)]);

      test('puts each chunk as it fills, then commits in one step', () async {
        await chunked.write('k', older);
        final replaced = await generationOf('k');
        forget();

        await chunked.writeStream('k', pieces(newer));

        final generation = await generationOf('k');
        expect(backing.writes, [
          for (var i = 0; i < 4; i++) chunked.chunkKeyFor('k', generation, i),
        ]);
        expect(backing.applied, hasLength(1));
        expect(backing.applied.single.puts, [
          'k${ChunkedBackend.manifestSuffix}',
        ]);
        expect(backing.applied.single.deletes, [
          for (var i = 0; i < 6; i++) chunked.chunkKeyFor('k', replaced, i),
        ]);
        expect(await chunked.read('k'), newer);
        expect(await recordKeys(), recordsOf('k', generation, 4));
      });

      test('a failed commit removes the chunks it put', () async {
        await chunked.write('k', older);
        backing.failNextApply();

        await expectLater(
          chunked.writeStream('k', pieces(newer)),
          throwsA(isA<WriteError>()),
        );

        expect(await chunked.read('k'), older);
        expect(await recordKeys(), recordsOf('k', await generationOf('k'), 6));
      });
    });

    group('copy', () {
      test('a missing source writes nothing', () async {
        forget();

        await expectLater(
          chunked.copy('missing', 'k'),
          throwsA(isA<ObjectNotFoundError>()),
        );

        expect(backing.writes, isEmpty);
        expect(backing.applied, isEmpty);
        expect(await recordKeys(), isEmpty);
      });

      test('commits the destination in one step', () async {
        await chunked.write('src', newer);
        await chunked.write('k', older);
        forget();

        await chunked.copy('src', 'k');

        expect(backing.applied, hasLength(1));
        expect(await chunked.read('k'), newer);
        expect(await recordKeys(), {
          ...recordsOf('src', await generationOf('src'), 4),
          ...recordsOf('k', await generationOf('k'), 4),
        });
      });
    });

    group('delete', () {
      test('removes the manifest and its chunks in one step', () async {
        await chunked.write('k', older);
        final generation = await generationOf('k');
        forget();

        await chunked.delete('k');

        expect(backing.applied, hasLength(1));
        expect(backing.applied.single.puts, isEmpty);
        expect(
          backing.applied.single.deletes,
          unorderedEquals(recordsOf('k', generation, 6)),
        );
        expect(backing.deleted, isEmpty);
        expect(await recordKeys(), isEmpty);
      });

      test('a key that was never written changes nothing', () async {
        await chunked.write('a__gallery', seq(200, 1));
        forget();

        await chunked.delete('a');

        expect(backing.applied, isEmpty);
        expect(backing.deleted, isEmpty);
        expect(backing.deletedPrefixes, isEmpty);
        expect(await chunked.read('a__gallery'), seq(200, 1));
      });

      test('a failed step leaves the object whole', () async {
        await chunked.write('k', older);
        backing.failNextApply();

        await expectLater(chunked.delete('k'), throwsA(isA<WriteError>()));

        expect(await chunked.read('k'), older);
      });

      test('removes the object in one step and the chunks of other generations '
          'in the next', () async {
        await chunked.write('k__gallery', seq(200, 1));
        await chunked.write('k', older);
        await memory.write('k__g3__c0', seq(chunkSize, 4));
        await memory.write('k__g0__c9', seq(chunkSize, 5));
        final generation = await generationOf('k');
        final gallery = await generationOf('k__gallery');
        forget();

        await chunked.delete('k');

        expect(backing.applied, hasLength(2));
        expect(
          backing.applied.first.deletes,
          unorderedEquals(recordsOf('k', generation, 6)),
        );
        expect(
          backing.applied.last.deletes,
          unorderedEquals({'k__g3__c0', 'k__g0__c9'}),
        );
        expect(await recordKeys(), recordsOf('k__gallery', gallery, 4));
      });
    });

    group('deletePrefix', () {
      Future<void> populate() async {
        await chunked.write('a', older);
        await chunked.write('a__gallery', seq(200, 1));
        await chunked.write('a__man', seq(100, 2));
        await chunked.write('b', seq(100, 3));
        await memory.write('a__gtmp__g0__c0', seq(chunkSize, 4));
        await memory.write('a__g7__c0', seq(chunkSize, 5));
      }

      test(
        'a__g removes the objects it names in one step, never by prefix',
        () async {
          await populate();
          forget();

          await chunked.deletePrefix('a__g');

          expect(backing.applied, hasLength(1));
          expect(backing.deletedPrefixes, isEmpty);
          expect(await chunked.read('a'), older);
          expect(await chunked.exists('a__gallery'), isFalse);
          expect(await chunked.read('a__man'), seq(100, 2));
          expect(await recordKeys(), isNot(contains('a__gtmp__g0__c0')));
          expect(await recordKeys(), contains('a__g7__c0'));
        },
      );

      test('a removes every object and record that begins with it', () async {
        await populate();

        await chunked.deletePrefix('a');

        expect(await recordKeys(), recordsOf('b', await generationOf('b'), 2));
        expect(backing.deletedPrefixes, isEmpty);
      });

      test(
        'a prefix that is empty or ends in a slash is one raw call',
        () async {
          await chunked.write('dir/x', seq(100, 1));
          await chunked.write('other', seq(100, 3));
          forget();

          await chunked.deletePrefix('dir/');
          await chunked.deletePrefix('');

          expect(backing.deletedPrefixes, ['dir/', '']);
          expect(backing.applied, isEmpty);
          expect(await recordKeys(), isEmpty);
        },
      );

      test('a failed step leaves every object whole', () async {
        await populate();
        backing.failNextApply();

        await expectLater(
          chunked.deletePrefix('a__g'),
          throwsA(isA<WriteError>()),
        );

        expect(await chunked.read('a__gallery'), seq(200, 1));
        expect(await chunked.read('a'), older);
      });

      test('small objects share one step', () async {
        for (var i = 0; i < 10; i++) {
          await chunked.write('p$i', seq(100, i));
        }
        forget();

        await chunked.deletePrefix('p');

        expect(backing.applied, hasLength(1));
        expect(await recordKeys(), isEmpty);
      });

      test(
        'objects too large to share a step each get their own, whole',
        () async {
          final large = seq(chunkSize * 520, 9);
          await chunked.write('p1', large);
          await chunked.write('p2', large);
          forget();

          await chunked.deletePrefix('p');

          expect(backing.applied, hasLength(2));
          for (final step in backing.applied) {
            expect(step.deletes, hasLength(521));
          }
          expect(await recordKeys(), isEmpty);
        },
      );
    });

    group('replaceMetadata', () {
      test(
        'keeps the generation, count and size, and the written time',
        () async {
          await chunked.write(
            'k',
            older,
            const WriteOptions(metadata: {'a': '1'}),
          );
          final before = (await chunked.head('k'))!.lastModified;
          await Future<void>.delayed(const Duration(milliseconds: 20));

          await chunked.replaceMetadata(
            'k',
            contentType: 'x/y',
            metadata: {'b': '2'},
          );

          final info = (await chunked.head('k'))!;
          expect(info.metadata, {'b': '2'});
          expect(info.contentType, 'x/y');
          expect(info.size, older.length);
          expect(info.lastModified, before);
          expect(await chunked.read('k'), older);
        },
      );

      test('a write that commits in between keeps its generation', () async {
        await chunked.write('k', older);
        backing.afterManifestHead = () => chunked.write('k', newer);

        await chunked.replaceMetadata('k', metadata: {'m': '1'});

        expect(await chunked.read('k'), newer);
        expect((await chunked.head('k'))!.metadata, {'m': '1'});
        expect(await recordKeys(), recordsOf('k', await generationOf('k'), 4));
      });

      test(
        'a missing key is a ObjectNotFoundError and creates nothing',
        () async {
          await expectLater(
            chunked.replaceMetadata('k', metadata: {'m': '1'}),
            throwsA(isA<ObjectNotFoundError>()),
          );
          expect(await recordKeys(), isEmpty);
        },
      );
    });

    group('list', () {
      test('reads each manifest once and no chunk', () async {
        await chunked.write('a', older);
        await chunked.write('b', newer);
        await chunked.write('a__gallery', seq(10, 1));
        forget();

        final listed = await chunked.list('');

        expect(listed.map((i) => i.key).toSet(), {'a', 'b', 'a__gallery'});
        expect(backing.lists, isEmpty);
        expect(backing.listedKeys, ['']);
        expect(backing.heads, hasLength(3));
        expect(backing.heads.toSet(), {
          for (final key in ['a', 'b', 'a__gallery'])
            '$key${ChunkedBackend.manifestSuffix}',
        });
      });

      test(
        'a prefix that ends inside the manifest suffix names no object',
        () async {
          await chunked.write('a', newer);

          expect(await chunked.list('a__man'), isEmpty);
        },
      );
    });
  });
}
