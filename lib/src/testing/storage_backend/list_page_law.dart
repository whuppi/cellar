import 'package:cellar/backend.dart';

import 'package:cellar/src/testing/kit/expect.dart';
import 'package:cellar/src/testing/kit/list_all.dart';
import 'package:cellar/src/testing/kit/suite.dart';
import 'package:cellar/src/testing/storage_backend/fixture_bytes.dart';

/// A listing walked a page at a time, with and without information.
void listPageLaw(Suite s, StorageBackend Function() backend) {
  final expect = s.expect;
  // ── listPage — a listing walked a page at a time ────────────────────
  s.group('listPage', () {
    // Keys chosen to trap an ordering assumption. A name shaped like an old
    // hidden record (`a__manifest`, `a__gallery`) is an ordinary caller key
    // now: listed, ordered and prefix-matched like any other key. The
    // siblings of the folders `b`, `dir` and `dir/sub` sort on both sides of
    // the `/` that opens the folder, and a folder's names do not sort the way
    // full keys do. A key and a folder of one name cannot share a filesystem,
    // so no key here is a prefix of another at a `/`.
    final trapKeys = <String>[
      'a',
      'a_',
      'a-b',
      'a.txt',
      'a__gallery',
      'a___z',
      'b/x',
      'b-b',
      'b.txt',
      'b_',
      'dir/k',
      'dir.k',
      'dir/sub/k',
      'dir/sub/deep/k',
      'dir/sub.k',
      'dir/sub-a/k',
      'dir/sub_b',
      'c/1',
      'c/2',
      'c/10',
      'c/sub/1',
      'x/y/z/w',
      'm.json',
      'n/o',
      'z',
    ];

    // `z` spans three chunk records on a chunked store.
    int sizeOf(String key) => key == 'z' ? 150 * 1024 : 10 + key.length;

    Future<void> fill() async {
      for (final key in trapKeys) {
        await backend().write(
          key,
          sized(sizeOf(key)),
          WriteOptions(contentType: 'text/plain', metadata: {'name': key}),
        );
      }
    }

    Future<List<ObjectEntry>> walk(
      String prefix,
      int limit, {
      bool withInfo = false,
      Future<void> Function(int pageNumber, List<ObjectEntry> seen)?
      betweenPages,
    }) async {
      final entries = <ObjectEntry>[];
      String? cursor;
      var pages = 0;
      do {
        final page = await backend().listPage(
          prefix,
          cursor: cursor,
          limit: limit,
          withInfo: withInfo,
        );
        expect(
          page.entries.length,
          lessThanOrEqualTo(limit),
          reason: 'a page never holds more than its limit',
        );
        entries.addAll(page.entries);
        cursor = page.cursor;
        pages++;
        expect(pages, lessThan(10000), reason: 'the walk must end');
        if (cursor != null && betweenPages != null) {
          await betweenPages(pages, entries);
        }
      } while (cursor != null);
      return entries;
    }

    /// The keys and the cursor of each page of a walk, in order.
    Future<({List<List<String>> keys, List<String?> cursors})> walkPages(
      String prefix,
      int limit, {
      bool withInfo = false,
    }) async {
      final keys = <List<String>>[];
      final cursors = <String?>[];
      String? cursor;
      do {
        final page = await backend().listPage(
          prefix,
          cursor: cursor,
          limit: limit,
          withInfo: withInfo,
        );
        keys.add([for (final entry in page.entries) entry.key]);
        cursor = page.cursor;
        cursors.add(cursor);
        expect(keys.length, lessThan(10000), reason: 'the walk must end');
      } while (cursor != null);
      return (keys: keys, cursors: cursors);
    }

    s.check('the fixture holds 25 keys in three folder depths', () {
      expect(trapKeys.toSet(), hasLength(25));
      expect(trapKeys.map((key) => key.split('/').length).toSet(), {
        1,
        2,
        3,
        4,
      });
    });

    for (final limit in [1, 4, 7, 100]) {
      s.check(
        'a walk with limit $limit returns every key exactly once',
        () async {
          await fill();
          final entries = await walk('', limit);
          expect(
            entries.map((entry) => entry.key).toList()..sort(),
            [...trapKeys]..sort(),
          );
        },
      );
    }

    s.check('an entry agrees with head for the same object', () async {
      await fill();
      for (final entry in await walk('', 4)) {
        final info = (await backend().head(entry.key))!;
        if (info.encrypted) {
          expect(entry.storedBytes, greaterThanOrEqualTo(info.size));
        } else {
          expect(entry.storedBytes, info.size, reason: entry.key);
        }
        expect(entry.lastModified, info.lastModified, reason: entry.key);
        expect(entry.lastModified.isUtc, isTrue, reason: entry.key);
      }
    });

    s.check('a page carries no information unless asked for it', () async {
      await fill();
      for (final entry in await walk('', 4)) {
        expect(entry.info, isNull, reason: entry.key);
      }
    });

    s.check('with information, each entry is what head answers', () async {
      await fill();
      for (final entry in await walk('', 4, withInfo: true)) {
        final head = (await backend().head(entry.key))!;
        final info = entry.info;
        expect(info, isNotNull, reason: entry.key);
        expect(info!.key, entry.key, reason: entry.key);
        expect(info.size, head.size, reason: entry.key);
        expect(info.contentType, head.contentType, reason: entry.key);
        expect(info.metadata, head.metadata, reason: entry.key);
        expect(info.lastModified, head.lastModified, reason: entry.key);
        expect(info.encrypted, head.encrypted, reason: entry.key);
        expect(info.etag, head.etag, reason: entry.key);
      }
    });

    s.check('the walk is the same with information and without it', () async {
      await fill();
      final plain = await walkPages('', 4);
      final withInfo = await walkPages('', 4, withInfo: true);
      expect(withInfo.keys, plain.keys, reason: 'the keys of each page');
      expect(
        withInfo.cursors,
        plain.cursors,
        reason: 'the cursor of each page',
      );
    });

    s.check('a prefix narrows a walk to the keys list returns', () async {
      await fill();
      // `a__g` and `a__man` are ordinary raw prefixes of caller keys: a name
      // shaped like an old hidden record is a caller key now; `dir/` ends in
      // `/`.
      for (final prefix in ['', 'a_', 'a__g', 'a__man', 'dir/', 'b']) {
        final listed = (await listAll(
          backend(),
          prefix,
        )).map((info) => info.key).toList();
        final walked = (await walk(
          prefix,
          4,
        )).map((entry) => entry.key).toList();
        expect(walked.toSet(), listed.toSet(), reason: 'prefix "$prefix"');
        expect(walked, hasLength(listed.length), reason: 'prefix "$prefix"');
      }
    });

    s.check('a limit below one is an ArgumentError', () async {
      await expectLater(
        backend().listPage('', limit: 0),
        throwsA(isA<ArgumentError>()),
      );
      await expectLater(
        backend().listPage('', limit: -3),
        throwsA(isA<ArgumentError>()),
      );
    });

    s.check('a cursor the backend cannot read is an ArgumentError', () async {
      await fill();
      await expectLater(
        backend().listPage('', cursor: '!not a cursor', limit: 4),
        throwsA(isA<ArgumentError>()),
      );
    });

    s.check('an empty bucket gives no entries and no cursor', () async {
      final page = await backend().listPage('', limit: 10);
      expect(page.entries, isEmpty);
      expect(page.cursor, isNull);
      expect(await walk('nothing/here', 3), isEmpty);
    });

    s.check('a key deleted between two pages breaks no walk', () async {
      await fill();
      final deleted = <String>{};
      final entries = await walk(
        '',
        4,
        betweenPages: (pageNumber, seen) async {
          if (pageNumber != 1) return;
          final seenKeys = seen.map((entry) => entry.key).toSet();
          final behind = seenKeys.first;
          final ahead = trapKeys.firstWhere((key) => !seenKeys.contains(key));
          deleted
            ..add(behind)
            ..add(ahead);
          await backend().delete(behind);
          await backend().delete(ahead);
        },
      );
      final keys = entries.map((entry) => entry.key).toList();
      expect(keys.toSet(), hasLength(keys.length), reason: 'no key twice');
      expect(
        keys.toSet().containsAll(trapKeys.toSet().difference(deleted)),
        isTrue,
        reason: 'every key that lived through the walk is returned',
      );
    });

    s.check('a volume is in no listing and no page where the stack hosts '
        'one', () async {
      final host = backend().capabilities.volumes;
      if (host == null) s.notApplicable('this backend hosts no volumes');
      await fill();
      const key = 'db/engine.sqlite';
      final before = (await listAll(backend(), '')).map((info) => info.key);
      await host.create(key);
      await host.create(before.first);
      for (final limit in [1, 4, 100]) {
        final keys = (await walk('', limit)).map((entry) => entry.key);
        expect(keys.toSet(), before.toSet(), reason: 'limit $limit');
        expect(keys.toSet(), hasLength(keys.length), reason: 'limit $limit');
      }
      expect(
        (await listAll(backend(), '')).map((info) => info.key),
        before,
        reason: 'the listing is as without volumes',
      );
    });
  });
}
