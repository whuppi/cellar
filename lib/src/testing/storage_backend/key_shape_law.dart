import 'dart:async';

import 'package:cellar/backend.dart';

import 'package:cellar/src/testing/kit/expect.dart';
import 'package:cellar/src/testing/kit/list_all.dart';
import 'package:cellar/src/testing/kit/suite.dart';
import 'package:cellar/src/testing/storage_backend/fixture_bytes.dart';

/// A key is never both an object and a folder of objects.
void keyShapeLaw(Suite s, StorageBackend Function() backend) {
  final expect = s.expect;
  // ── a key is an object or a folder of objects, never both ────────────
  //
  // A store that keeps an object as a file at its key's path cannot hold
  // `a` and `a/x` together, so every backend applies that limit.
  s.group('a key is never both an object and a folder of objects', () {
    final creations = <String, Future<void> Function(String key)>{
      'write': (key) => backend().write(key, bytes('new')),
      'writeStream': (key) =>
          backend().writeStream(key, Stream.value(bytes('new'))),
      'copy': (key) => backend().copy('source', key),
    };

    Matcher conflict(String key, String conflictsWith) =>
        isA<KeyConflictError>()
            .having((e) => e.key, 'key', key)
            .having((e) => e.conflictsWith, 'conflictsWith', conflictsWith);

    s.setUp(() => backend().write('source', bytes('source')));

    for (final creation in creations.entries) {
      s.group(creation.key, () {
        s.check('refuses a key below an object, naming both', () async {
          await backend().write('a', bytes('first'));
          await expectLater(
            creation.value('a/x'),
            throwsA(conflict('a/x', 'a')),
          );
          expect(await backend().read('a'), equals(bytes('first')));
          expect(await backend().exists('a/x'), isFalse);
          expect(await listAll(backend(), 'a'), hasLength(1));
        });

        s.check(
          'refuses the key of a folder of objects, naming both',
          () async {
            await backend().write('a/x', bytes('first'));
            await expectLater(
              creation.value('a'),
              throwsA(conflict('a', 'a/x')),
            );
            expect(await backend().read('a/x'), equals(bytes('first')));
            expect(await backend().exists('a'), isFalse);
            expect(await listAll(backend(), 'a'), hasLength(1));
          },
        );

        s.check('names an object far below the key', () async {
          await backend().write('a/b/c/x', bytes('first'));
          await expectLater(
            creation.value('a'),
            throwsA(conflict('a', 'a/b/c/x')),
          );
        });

        s.check('names the nearest ancestor that is an object', () async {
          await backend().write('a/b', bytes('first'));
          await expectLater(
            creation.value('a/b/c/d'),
            throwsA(conflict('a/b/c/d', 'a/b')),
          );
          expect(await backend().exists('a/b/c/d'), isFalse);
        });

        s.check('accepts siblings', () async {
          await creation.value('a');
          await creation.value('a_');
          await creation.value('a.x');
          await creation.value('b/x');
          await creation.value('b/y');
          expect(await backend().exists('a'), isTrue);
          expect(await backend().exists('a_'), isTrue);
          expect(await backend().exists('a.x'), isTrue);
          expect(await backend().exists('b/x'), isTrue);
          expect(await backend().exists('b/y'), isTrue);
        });

        s.check('accepts the key below an object once it is deleted', () async {
          await backend().write('a', bytes('first'));
          await backend().delete('a');
          await creation.value('a/x');
          expect(await backend().exists('a/x'), isTrue);
        });

        s.check('accepts the key of a folder, and the key below an object, once the object is deleted', () async {
          await backend().write('a/b/x', bytes('first'));
          await backend().delete('a/b/x');
          await creation.value('a');
          expect(await backend().exists('a'), isTrue);
          await backend().delete('a');
          await backend().write('a/b/x', bytes('again'));
          expect(await backend().read('a/b/x'), equals(bytes('again')));
        });

        s.check('an overwrite is never a conflict', () async {
          await creation.value('a');
          await creation.value('a');
          await creation.value('b/x');
          await creation.value('b/x');
          expect(await backend().exists('a'), isTrue);
          expect(await backend().exists('b/x'), isTrue);
        });
      });
    }

    s.check('a refused write leaves the objects as they were', () async {
      await backend().write(
        'a',
        bytes('first'),
        const WriteOptions(contentType: 'c/t', metadata: {'m': '1'}),
      );
      await backend().write('d/x', bytes('second'));
      await expectLater(
        backend().write(
          'a/x',
          bytes('new'),
          const WriteOptions(metadata: {'n': '2'}),
        ),
        throwsA(isA<KeyConflictError>()),
      );
      await expectLater(
        backend().write(
          'd',
          bytes('new'),
          const WriteOptions(metadata: {'n': '2'}),
        ),
        throwsA(isA<KeyConflictError>()),
      );
      final a = (await backend().head('a'))!;
      expect(a.contentType, 'c/t');
      expect(a.metadata, {'m': '1'});
      expect(await backend().read('a'), equals(bytes('first')));
      expect(await backend().read('d/x'), equals(bytes('second')));
      expect(await backend().exists('d'), isFalse);
      expect(
        [for (final info in await listAll(backend(), '')) info.key]..sort(),
        ['a', 'd/x', 'source'],
      );
    });
  });
}
