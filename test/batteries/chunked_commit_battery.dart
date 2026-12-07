import 'dart:typed_data';

import 'package:cellar/cellar_lowlevel.dart';
import 'package:test/test.dart';

import '../harness/faulty_backend.dart';
import '../harness/in_memory_backend.dart';

/// What the chunked layer leaves in its backing when an operation fails, and
/// which records it takes for an object's own.
void runChunkedCommitBattery() {
  group('ChunkedBackend commit', () {
    const chunkSize = 64;
    late InMemoryBackend memory;
    late FaultyBackend backing;
    late ChunkedBackend chunked;

    void reset() {
      memory = InMemoryBackend();
      backing = FaultyBackend(memory);
      chunked = ChunkedBackend(inner: backing, chunkSize: chunkSize);
    }

    setUp(reset);

    Uint8List seq(int n, int salt) =>
        Uint8List.fromList(List.generate(n, (i) => (i + salt) % 256));

    // The older object is the longer one, so a failed or half-reclaimed
    // overwrite leaves chunks past the end of what replaces it.
    final older = seq(chunkSize * 6, 0);
    final newer = seq(chunkSize * 3 + 8, 7);
    final shorter = seq(10, 3);

    Future<Set<String>> recordKeys() async => {
      for (final info in await memory.list('')) info.key,
    };

    /// The backing records the manifest of [key] names, and its manifest.
    Future<Set<String>> recordsNamedBy(String key) async {
      final manifest = await chunked.manifestFor(key);
      if (manifest == null) return {};
      return {
        '$key${ChunkedBackend.manifestSuffix}',
        for (var i = 0; i < manifest.chunkCount; i++)
          chunked.chunkKeyFor(key, manifest.generation, i),
      };
    }

    group('a key never destroys another', () {
      test('deleting a key that was never written', () async {
        await chunked.write('a__gallery', seq(200, 1));
        await chunked.write('a__g0__c0', seq(100, 2));

        await chunked.delete('a');
        await chunked.write('a', shorter);
        await chunked.delete('a');

        expect(await chunked.read('a__gallery'), seq(200, 1));
        expect(await chunked.read('a__g0__c0'), seq(100, 2));
        expect(await chunked.exists('a'), isFalse);
        expect(backing.deletedPrefixes, isEmpty);
      });

      for (final streamed in [false, true]) {
        test('writing a key over a stray chunk record, '
            '${streamed ? 'streamed' : 'buffered'}', () async {
          await chunked.write('a__gallery', seq(200, 1));
          // What a write of `a` that died after its first chunk leaves.
          await memory.write('a__g0__c0', seq(chunkSize, 4));

          if (streamed) {
            await chunked.writeStream('a', Stream.value(shorter));
          } else {
            await chunked.write('a', shorter);
          }

          expect(await chunked.read('a'), shorter);
          expect(await chunked.read('a__gallery'), seq(200, 1));
          expect(backing.deletedPrefixes, isEmpty);
          expect(await recordKeys(), {
            ...await recordsNamedBy('a'),
            ...await recordsNamedBy('a__gallery'),
          });
        });
      }

      test('overwriting, copying and deleting a key', () async {
        await chunked.write('a__gallery', seq(200, 1));
        await chunked.write('a', older);
        await chunked.write('a', shorter);
        await chunked.copy('a__gallery', 'a');
        await chunked.delete('a');

        expect(await chunked.read('a__gallery'), seq(200, 1));
        expect(backing.deletedPrefixes, isEmpty);
      });
    });

    group('a failed write leaves the old object and no leftovers', () {
      Future<void> everyFailurePoint(
        String label,
        Future<void> Function() operation, {
        required Uint8List replacement,
        Future<void> Function()? beforeFailing,
        Future<Set<String>> Function()? otherRecords,
      }) async {
        var reachedEnd = false;
        for (var n = 1; n <= 30 && !reachedEnd; n++) {
          reset();
          await chunked.write('k', older);
          await beforeFailing?.call();
          backing.failWriteAt(n);

          Object? error;
          try {
            await operation();
          } on WriteError catch (e) {
            error = e;
          }
          backing.heal();
          reachedEnd = error == null;

          final reason = '$label, write $n failing';
          expect(
            await chunked.read('k'),
            anyOf(equals(older), equals(replacement)),
            reason: reason,
          );

          await chunked.write('k', shorter);
          expect(await chunked.read('k'), shorter, reason: reason);
          expect(await recordKeys(), {
            ...await recordsNamedBy('k'),
            ...?await otherRecords?.call(),
          }, reason: '$reason, then a shorter write');
        }
        expect(reachedEnd, isTrue, reason: '$label never completed');
      }

      test('write', () async {
        await everyFailurePoint(
          'write',
          () => chunked.write('k', newer),
          replacement: newer,
        );
      });

      test('writeStream', () async {
        await everyFailurePoint(
          'writeStream',
          () => chunked.writeStream(
            'k',
            Stream.fromIterable([newer.sublist(0, 90), newer.sublist(90)]),
          ),
          replacement: newer,
        );
      });

      test('copy', () async {
        await everyFailurePoint(
          'copy',
          () => chunked.copy('src', 'k'),
          replacement: newer,
          beforeFailing: () => chunked.write('src', newer),
          otherRecords: () => recordsNamedBy('src'),
        );
      });

      test('a source stream that fails midway', () async {
        await chunked.write('k', older);
        Stream<List<int>> failing() async* {
          yield newer;
          throw StateError('the source broke');
        }

        await expectLater(
          chunked.writeStream('k', failing()),
          throwsA(isA<StateError>()),
        );

        expect(await chunked.read('k'), older);
        await chunked.write('k', shorter);
        expect(await recordKeys(), await recordsNamedBy('k'));
      });
    });

    group(
      'a failed delete never leaves a key that lists but cannot be read',
      () {
        test('delete', () async {
          var reachedEnd = false;
          for (var n = 1; n <= 30 && !reachedEnd; n++) {
            reset();
            await chunked.write('k', older);
            backing.failDeleteAt(n);

            Object? error;
            try {
              await chunked.delete('k');
            } on WriteError catch (e) {
              error = e;
            }
            backing.heal();
            reachedEnd = error == null;

            final reason = 'delete $n failing';
            final listed = (await chunked.list('')).any((i) => i.key == 'k');
            expect(await chunked.exists('k'), listed, reason: reason);
            if (listed) {
              expect(await chunked.read('k'), older, reason: reason);
            } else {
              expect(await chunked.head('k'), isNull, reason: reason);
            }

            await chunked.delete('k');
            expect(
              await recordKeys(),
              isEmpty,
              reason: '$reason, then a retry',
            );
          }
          expect(reachedEnd, isTrue, reason: 'delete never completed');
        });
      },
    );

    group('delete leaves nothing behind', () {
      test('not the chunks of another generation either', () async {
        await chunked.write('k__gallery', seq(200, 1));
        await chunked.write('k', older);
        await memory.write('k__g3__c0', seq(chunkSize, 4));
        await memory.write('k__g0__c9', seq(chunkSize, 5));

        await chunked.delete('k');

        expect(await recordKeys(), await recordsNamedBy('k__gallery'));
        expect(await chunked.read('k__gallery'), seq(200, 1));
        expect(backing.deletedPrefixes, isEmpty);
      });
    });

    group('list', () {
      test(
        'a prefix that ends inside the manifest suffix names no object',
        () async {
          await chunked.write('a', newer);

          expect(await chunked.list('a__man'), isEmpty);
        },
      );
    });

    group('deletePrefix', () {
      Future<void> populate() async {
        await chunked.write('a', older);
        await chunked.write('a__gallery', seq(200, 1));
        await chunked.write('a__man', seq(100, 2));
        await chunked.write('b', seq(100, 3));
        // Records of a key that has no manifest: a write that never
        // committed, and a generation the manifest of `a` does not name.
        await memory.write('a__gtmp__g0__c0', seq(chunkSize, 4));
        await memory.write('a__g7__c0', seq(chunkSize, 5));
      }

      test('a__g removes the objects it names and leaves a whole', () async {
        await populate();

        await chunked.deletePrefix('a__g');

        expect(await chunked.read('a'), older);
        expect(await chunked.exists('a__gallery'), isFalse);
        expect(await chunked.read('a__man'), seq(100, 2));
        expect(await chunked.read('b'), seq(100, 3));
        expect(await recordKeys(), isNot(contains('a__gtmp__g0__c0')));
        expect(await recordKeys(), contains('a__g7__c0'));
        expect(backing.deletedPrefixes, isEmpty);
      });

      test('a__man removes that object and leaves a whole', () async {
        await populate();

        await chunked.deletePrefix('a__man');

        expect(await chunked.read('a'), older);
        expect(await chunked.exists('a__man'), isFalse);
        expect(await chunked.read('a__gallery'), seq(200, 1));
        expect(backing.deletedPrefixes, isEmpty);
      });

      test(
        'a removes every object and every record that begins with it',
        () async {
          await populate();

          await chunked.deletePrefix('a');

          expect(await recordKeys(), await recordsNamedBy('b'));
          expect(await chunked.read('b'), seq(100, 3));
          expect(backing.deletedPrefixes, isEmpty);
        },
      );

      test(
        'a prefix that is empty or ends in a slash is one raw call',
        () async {
          await chunked.write('dir/x', seq(100, 1));
          await chunked.write('dir/y', seq(100, 2));
          await chunked.write('other', seq(100, 3));

          await chunked.deletePrefix('dir/');

          expect(backing.deletedPrefixes, ['dir/']);
          expect(await recordKeys(), await recordsNamedBy('other'));

          await chunked.deletePrefix('');

          expect(backing.deletedPrefixes, ['dir/', '']);
          expect(await recordKeys(), isEmpty);
        },
      );

      test(
        'a failed removal leaves a key that reads whole or is gone',
        () async {
          var reachedEnd = false;
          for (var n = 1; n <= 40 && !reachedEnd; n++) {
            reset();
            await populate();
            backing.failDeleteAt(n);
            Object? error;
            try {
              await chunked.deletePrefix('a__g');
            } on WriteError catch (e) {
              error = e;
            }
            backing.heal();
            reachedEnd = error == null;

            final listed = (await chunked.list('')).map((i) => i.key).toSet();
            for (final key in listed) {
              await chunked.read(key); // never listed and unreadable
            }
            expect(await chunked.read('a'), older, reason: 'delete $n failing');
          }
          expect(reachedEnd, isTrue);
        },
      );
    });

    group('a metadata change', () {
      test('between its read and its write is not overtaken by a write that '
          'starts in between: the write commits after it', () async {
        await chunked.write('k', older);
        Future<void>? write;
        backing.afterManifestHead = () async {
          write = chunked.write('k', newer);
        };

        await chunked.replaceMetadata('k', metadata: {'m': '1'});
        await write;

        expect(await chunked.read('k'), newer);
        expect((await chunked.head('k'))!.metadata, isEmpty);
      });
    });

    // The caller wrote `dir/k`; the records `dir/k__manifest` and
    // `dir/k__g0__c3` are the layer's own, and a caller cannot use them.
    group('an error names the key the caller used', () {
      const key = 'dir/k';

      Matcher writeFailure(String named) => allOf(
        isA<WriteError>().having((e) => e.key, 'key', named),
        isA<WriteError>().having((e) => e.cause, 'cause', 'injected'),
      );

      Matcher readFailure(String named) => allOf(
        isA<ReadError>().having((e) => e.key, 'key', named),
        isA<ReadError>().having((e) => e.cause, 'cause', 'injected'),
      );

      // Six chunks and the manifest are seven puts.
      const puts = 7;

      test('every put of write', () async {
        for (var n = 1; n <= puts; n++) {
          reset();
          backing.failWriteAt(n);
          await expectLater(
            chunked.write(key, older),
            throwsA(writeFailure(key)),
            reason: 'put $n failing',
          );
        }
      });

      test('every put of writeStream', () async {
        for (var n = 1; n <= puts; n++) {
          reset();
          backing.failWriteAt(n);
          await expectLater(
            chunked.writeStream(key, Stream.value(older)),
            throwsA(writeFailure(key)),
            reason: 'put $n failing',
          );
        }
      });

      test('every chunk read of read', () async {
        for (var n = 1; n <= 6; n++) {
          reset();
          await chunked.write(key, older);
          backing.failReadAt(n);
          await expectLater(
            chunked.read(key),
            throwsA(readFailure(key)),
            reason: 'read $n failing',
          );
        }
      });

      test('a chunk read of readRange and readStream', () async {
        await chunked.write(key, older);
        backing.failReadAt(1);
        await expectLater(
          chunked.readRange(key, start: 0, length: 10),
          throwsA(readFailure(key)),
        );
        backing.failReadAt(1);
        await expectLater(
          chunked.readStream(key).toList(),
          throwsA(readFailure(key)),
        );
      });

      test('the manifest update of replaceMetadata', () async {
        await chunked.write(key, older);
        backing.failReplaceMetadata();
        await expectLater(
          chunked.replaceMetadata(key, metadata: {'a': '1'}),
          throwsA(writeFailure(key)),
        );
      });

      test('a record delete of delete', () async {
        for (var n = 1; n <= puts; n++) {
          reset();
          await chunked.write(key, older);
          backing.failDeleteAt(n);
          await expectLater(
            chunked.delete(key),
            throwsA(writeFailure(key)),
            reason: 'delete $n failing',
          );
        }
      });

      test('copy names the source for a read and the destination for a '
          'put', () async {
        await chunked.write(key, older);
        backing.failReadAt(2);
        await expectLater(
          chunked.copy(key, 'dir/copy'),
          throwsA(readFailure(key)),
        );
        backing.heal();
        backing.failWriteAt(2);
        await expectLater(
          chunked.copy(key, 'dir/copy'),
          throwsA(writeFailure('dir/copy')),
        );
      });

      test('deletePrefix and list name the prefix', () async {
        await chunked.write('p1', older);
        await chunked.write('p2', older);
        backing.failDeleteAt(1);
        await expectLater(
          chunked.deletePrefix('p'),
          throwsA(writeFailure('p')),
        );
      });

      test('an error that already names the key is kept as it is', () async {
        await expectLater(
          chunked.read('missing'),
          throwsA(
            isA<ObjectNotFoundError>().having((e) => e.key, 'key', 'missing'),
          ),
        );
        await expectLater(
          chunked.replaceMetadata('missing'),
          throwsA(
            isA<ObjectNotFoundError>().having((e) => e.key, 'key', 'missing'),
          ),
        );
      });

      test('a damaged chunk names the key and what is missing', () async {
        await chunked.write(key, older);
        final generation = (await chunked.manifestFor(key))!.generation;
        await memory.delete(chunked.chunkKeyFor(key, generation, 2));
        await expectLater(
          chunked.read(key),
          throwsA(
            isA<CorruptedObjectError>()
                .having((e) => e.key, 'key', key)
                .having((e) => e.cause, 'cause', contains('chunk 2')),
          ),
        );
      });
    });
  });
}
