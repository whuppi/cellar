import 'dart:async';

import 'package:cellar/backend.dart';

import 'package:cellar/src/testing/kit/expect.dart';
import 'package:cellar/src/testing/kit/suite.dart';
import 'package:cellar/src/testing/storage_backend/fixture_bytes.dart';

/// An object that cannot be read harms nothing but itself, and can always be
/// removed or replaced.
void damagedObjectLaw(
  Suite s,
  StorageBackend Function() backend,
  FutureOr<void> Function(StorageBackend backend, String key)? damageObject,
) {
  final expect = s.expect;

  /// Three objects, the middle one damaged, and what `head` of it throws.
  Future<void> plant() async {
    if (damageObject == null) {
      s.notApplicable('the suite was given no damageObject');
    }
    for (final key in ['a', 'b', 'c']) {
      await backend().write(key, bytes('old-$key'));
    }
    await damageObject(backend(), 'b');
    await expectLater(
      backend().head('b'),
      throwsA(isA<StorageError>()),
      reason: 'damageObject must make head of the object fail',
    );
  }

  Future<Set<String>> listed() async => {
    for (final entry in (await backend().listPage('', limit: 10)).entries)
      entry.key,
  };

  Future<void> move(String from, String to) =>
      StorageScope(backend()).move(from, to);

  s.group('a damaged object', () {
    s.check('keeps its entry in a listing, with no info, beside the '
        'others', () async {
      await plant();
      for (final withInfo in [false, true]) {
        final paged = <ObjectEntry>[];
        String? cursor;
        do {
          final page = await backend().listPage(
            '',
            cursor: cursor,
            limit: 1,
            withInfo: withInfo,
          );
          paged.addAll(page.entries);
          cursor = page.cursor;
        } while (cursor != null);
        final whole = await backend().listPage(
          '',
          limit: 10,
          withInfo: withInfo,
        );
        final walked = await backend().walk('', withInfo: withInfo).toList();
        for (final entries in [paged, whole.entries, walked]) {
          expect([
            for (final entry in entries) entry.key,
          ], unorderedEquals(['a', 'b', 'c']));
          for (final entry in entries) {
            expect(
              entry.info,
              withInfo && entry.key != 'b'
                  ? await backend().head(entry.key)
                  : null,
              reason: entry.key,
            );
          }
        }
      }
      expect(await backend().exists('b'), isTrue);
    });

    s.check('is removed by a delete', () async {
      await plant();
      await backend().delete('b');
      expect(await backend().exists('b'), isFalse);
      expect(await backend().head('b'), isNull);
      expect(await listed(), {'a', 'c'});
    });

    s.check('is removed by a prefix delete, and by a clear', () async {
      await plant();
      await backend().deletePrefix('');
      expect(await listed(), isEmpty);
      final clearer = backend().capabilities.clearer;
      if (clearer == null) return;
      await plant();
      await clearer.clear();
      expect(await listed(), isEmpty);
    });

    final writes = <String, Future<void> Function(WriteOptions options)>{
      'write': (options) => backend().write('b', bytes('fresh'), options),
      'writeStream': (options) =>
          backend().writeStream('b', Stream.value(bytes('fresh')), options),
    };
    for (final MapEntry(key: name, value: write) in writes.entries) {
      s.check('is replaced by a $name with no condition', () async {
        await plant();
        await write(
          const WriteOptions(contentType: 'c/t', metadata: {'m': '1'}),
        );
        expect(await backend().read('b'), equals(bytes('fresh')));
        final head = (await backend().head('b'))!;
        expect(head.size, 5);
        expect(head.contentType, 'c/t');
        expect(head.metadata, {'m': '1'});
        expect(await backend().read('a'), equals(bytes('old-a')));
      });
    }

    s.check('is left as it is by a call with a condition', () async {
      await plant();
      if (!backend().capabilities.conditions) {
        s.notApplicable('this backend checks no conditions');
      }
      final cannotCompare = throwsA(isA<StorageError>());
      final somethingThere = throwsA(
        isA<PreconditionFailedError>().having((e) => e.key, 'key', 'b'),
      );
      for (final write in writes.values) {
        await expectLater(
          write(const WriteOptions(ifMatch: 'no-such-etag')),
          cannotCompare,
        );
        await expectLater(
          write(const WriteOptions(ifAbsent: true)),
          somethingThere,
        );
      }
      await expectLater(
        backend().delete('b', ifMatch: 'no-such-etag'),
        cannotCompare,
      );
      expect(await listed(), {'a', 'b', 'c'});
      await expectLater(
        backend().head('b'),
        throwsA(isA<StorageError>()),
        reason: 'the damaged object still stands',
      );
    });

    s.check('is replaced by a copy and by a move onto it', () async {
      await plant();
      await backend().copy('a', 'b');
      expect(await backend().read('b'), equals(bytes('old-a')));
      expect(await backend().head('b'), isNotNull);
      await damageObject!(backend(), 'b');
      await move('c', 'b');
      expect(await backend().read('b'), equals(bytes('old-c')));
      expect(await listed(), {'a', 'b'});
    });

    s.check('is no source of a copy or a move, which fail and change '
        'nothing', () async {
      await plant();
      for (final to in ['new', 'a']) {
        await expectLater(
          backend().copy('b', to),
          throwsA(isA<StorageError>()),
        );
        await expectLater(move('b', to), throwsA(isA<StorageError>()));
      }
      expect(await listed(), {'a', 'b', 'c'});
      expect(await backend().read('a'), equals(bytes('old-a')));
    });
  });
}
