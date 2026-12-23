import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:cellar/backend.dart';

import '../kit/contract_check.dart';
import '../kit/expect.dart';
import '../kit/list_all.dart';
import '../kit/real_time.dart';
import '../kit/report.dart';
import '../kit/suite.dart';

/// The [StorageBackend] contract, as an executable specification.
///
/// Every backend cellar ships — Local, IndexedDb, Chunked, Encrypted, plus
/// any custom [StorageBackend] — must pass this suite identically. That
/// uniformity is the entire point of the interface: `on ObjectNotFoundError`,
/// prefix listing, metadata round-trips, and range reads must mean the same
/// thing on every substrate. Divergence is a bug in the backend, not a reason
/// to loosen the contract.
///
/// The suite asserts nothing: [checks] are the individual promises and [run]
/// reports what a backend did with them.
final class StorageBackendConformance {
  /// A suite over the backends [create] makes.
  const StorageBackendConformance({
    required this.create,
    this.checkBound = defaultCheckBound,
    this.timeFactor = 1,
  });

  /// A fresh, empty backend for each check.
  final FutureOr<StorageBackend> Function() create;

  /// How long one check may run before it fails naming itself, at a desk.
  final Duration checkBound;

  /// Multiplies [checkBound], for a machine slower than a desk.
  final double timeFactor;

  /// Every check, in order. The list is the same for every backend: a check
  /// that is about a capability answers [CheckOutcome.notApplicable] at run
  /// time.
  ///
  /// Each run of a check has its own variables, cleanups and expectations, so
  /// two checks may run at the same time when `create` gives each its own
  /// backend. A check that a timeout gave up may still be using the backend
  /// `create` gave it.
  List<ContractCheck> get checks => collectChecks(
    (suite) => storageBackendChecks(suite, create),
    bound: checkBound * timeFactor,
  );

  /// Runs every check and reports; asserts nothing.
  Future<ConformanceReport> run() =>
      reportOf('StorageBackend conformance', checks);
}

/// The tag of the one check about a platform handle, which only a backend
/// that hands one out must pass.
const String materializeTag = 'materialize';

/// Declares every check of the contract on [s].
void storageBackendChecks(Suite s, FutureOr<StorageBackend> Function() create) {
  final expect = s.expect;
  late StorageBackend backend;
  s.setUp(() async => backend = await create());

  Uint8List bytes(String s) => Uint8List.fromList(utf8.encode(s));
  Uint8List sized(int n) =>
      Uint8List.fromList(List<int>.generate(n, (i) => i & 0xFF));

  Future<Uint8List> drain(Stream<List<int>> s) async {
    final out = BytesBuilder(copy: false);
    await for (final chunk in s) {
      out.add(chunk);
    }
    return out.takeBytes();
  }

  // ── Round-trip ──────────────────────────────────────────────────────
  s.group('round-trip', () {
    s.check('write then read returns the same bytes', () async {
      final data = bytes('hello world');
      await backend.write('a/b', data);
      expect(await backend.read('a/b'), equals(data));
    });

    s.check('empty object round-trips', () async {
      await backend.write('empty', Uint8List(0));
      expect(await backend.read('empty'), isEmpty);
      expect((await backend.head('empty'))!.size, 0);
    });

    s.check('multi-chunk object round-trips (200 KiB)', () async {
      final data = sized(200 * 1024);
      await backend.write('big', data);
      expect(await backend.read('big'), equals(data));
      expect((await backend.head('big'))!.size, data.length);
    });

    s.check('writeStream then readStream returns the same bytes', () async {
      final data = sized(200 * 1024);
      await backend.writeStream('s', Stream<List<int>>.value(data));
      expect(await drain(backend.readStream('s')), equals(data));
    });

    s.check('overwrite replaces the prior content', () async {
      await backend.write('k', bytes('first'));
      await backend.write('k', bytes('second'));
      expect(await backend.read('k'), equals(bytes('second')));
    });
  });

  // ── Concurrency + cancellation ──────────────────────────────────────
  s.group('concurrent and cancelled operations', () {
    s.check('parallel writes to distinct keys all land intact', () async {
      await Future.wait([
        for (var i = 0; i < 8; i++)
          backend.write('par/$i', sized(10 * 1024 + i)),
      ]);
      for (var i = 0; i < 8; i++) {
        expect(await backend.read('par/$i'), equals(sized(10 * 1024 + i)));
      }
    });

    s.check('cancelling a readStream mid-flight corrupts nothing', () async {
      final data = sized(200 * 1024);
      await backend.write('c', data);
      // Take the first event, then cancel the subscription.
      final first = await backend.readStream('c').first;
      expect(first, isNotEmpty);
      // The object must be fully readable afterwards.
      expect(await backend.read('c'), equals(data));
    });
  });

  // ── Write atomicity — a failed stream never leaves a torn object ────
  s.group('failed writeStream', () {
    Stream<List<int>> failingSource() async* {
      // Enough bytes to cross chunk boundaries on chunked stores.
      yield sized(100 * 1024);
      yield sized(60 * 1024);
      throw StateError('source died mid-stream');
    }

    s.check('leaves the previous object fully intact', () async {
      final original = sized(150 * 1024);
      await backend.write('w', original);
      await expectLater(
        backend.writeStream('w', failingSource()),
        throwsA(anything),
      );
      expect(
        await backend.read('w'),
        equals(original),
        reason:
            'a failed overwrite must serve the old object, never a '
            'torn mix of old and new bytes',
      );
      expect((await backend.head('w'))!.size, original.length);
    });

    s.check('leaves no readable object on a failed first write', () async {
      await expectLater(
        backend.writeStream('fresh', failingSource()),
        throwsA(anything),
      );
      expect(await backend.exists('fresh'), isFalse);
      expect(await backend.head('fresh'), isNull);
    });
  });

  // ── Typed errors on a missing key ───────────────────────────────────
  s.group('missing key', () {
    s.check('read throws ObjectNotFoundError', () {
      expect(backend.read('nope'), throwsA(isA<ObjectNotFoundError>()));
    });
    s.check('readStream throws ObjectNotFoundError', () {
      expect(
        drain(backend.readStream('nope')),
        throwsA(isA<ObjectNotFoundError>()),
      );
    });
    s.check('readRange throws ObjectNotFoundError', () {
      expect(
        backend.readRange('nope', start: 0, length: 1),
        throwsA(isA<ObjectNotFoundError>()),
      );
    });
    s.check('head returns null', () async {
      expect(await backend.head('nope'), isNull);
    });
    s.check('exists returns false', () async {
      expect(await backend.exists('nope'), isFalse);
    });
    s.check('delete of a missing key is a no-op', () async {
      await backend.delete('nope'); // must not throw
    });
  });

  // ── Metadata contract ───────────────────────────────────────────────
  s.group('metadata', () {
    s.check('head reports every non-null contract field', () async {
      await backend.write(
        'm',
        bytes('x'),
        const WriteOptions(contentType: 'text/plain', metadata: {'k': 'v'}),
      );
      final info = (await backend.head('m'))!;
      expect(info.key, 'm');
      expect(info.size, 1);
      expect(info.contentType, 'text/plain');
      expect(info.metadata['k'], 'v');
      // ObjectInfo.lastModified is documented as UTC on every backend.
      expect(
        info.lastModified.isUtc,
        isTrue,
        reason: 'ObjectInfo.lastModified must be UTC',
      );
    });

    s.check('contentType + metadata round-trip through list', () async {
      await backend.write(
        'p/1',
        bytes('a'),
        const WriteOptions(contentType: 'image/png', metadata: {'tag': 't'}),
      );
      final info = (await listAll(
        backend,
        'p/',
      )).firstWhere((o) => o.key == 'p/1');
      expect(info.contentType, 'image/png');
      expect(info.metadata['tag'], 't');
    });

    s.check('exists is true after write, false after delete', () async {
      await backend.write('e', bytes('x'));
      expect(await backend.exists('e'), isTrue);
      await backend.delete('e');
      expect(await backend.exists('e'), isFalse);
      expect(await backend.head('e'), isNull);
    });
  });

  // ── replaceMetadata — replace semantics ──────────────────────────────
  s.group('replaceMetadata', () {
    s.check(
      'replaces contentType + metadata and leaves bytes intact',
      () async {
        await backend.write(
          'u',
          bytes('body'),
          const WriteOptions(contentType: 'a/a', metadata: {'old': '1'}),
        );
        await backend.replaceMetadata(
          'u',
          contentType: 'b/b',
          metadata: {'new': '2'},
        );
        final info = (await backend.head('u'))!;
        expect(info.contentType, 'b/b');
        expect(info.metadata['new'], '2');
        expect(
          info.metadata.containsKey('old'),
          isFalse,
          reason: 'replaceMetadata replaces, it does not merge',
        );
        expect(
          await backend.read('u'),
          equals(bytes('body')),
          reason: 'replaceMetadata must not touch the object bytes',
        );
        // The bytes must stay reachable through EVERY read path after a
        // metadata update — on encrypted backends this catches an internal
        // flag being cleared, which would make readStream/head see ciphertext.
        expect(
          await drain(backend.readStream('u')),
          equals(bytes('body')),
          reason: 'readStream must survive a metadata update',
        );
        expect(
          (await backend.head('u'))!.size,
          bytes('body').length,
          reason: 'head must still report the original size after update',
        );
      },
    );

    s.check(
      'does not move lastModified: age is the age of the bytes',
      () async {
        await backend.write('u', bytes('body'));
        final before = (await backend.head('u'))!.lastModified;
        // The clocks differ by backend (milliseconds, file-system ticks), so
        // the wait is real time, long enough to move every one of them.
        await clockMovesOn(
          const Duration(milliseconds: 50),
          so: 'a later time would show on a clock that stamps the date',
        );

        await backend.replaceMetadata('u', metadata: {'a': '1'});

        expect((await backend.head('u'))!.lastModified, before);
        final listed = (await listAll(
          backend,
          '',
        )).singleWhere((i) => i.key == 'u');
        expect(listed.lastModified, before);
      },
    );

    s.check(
      'a missing key throws ObjectNotFoundError and creates nothing',
      () async {
        await expectLater(
          backend.replaceMetadata('missing', contentType: 'a/a'),
          throwsA(isA<ObjectNotFoundError>()),
        );
        expect(await backend.head('missing'), isNull);
        expect(await listAll(backend, ''), isEmpty);
      },
    );
  });

  // ── list + deletePrefix — RAW string-prefix contract (S3-style) ─────
  s.group('list and deletePrefix', () {
    s.check('list returns exactly the objects under a prefix', () async {
      await backend.write('d/1', bytes('1'));
      await backend.write('d/2', bytes('2'));
      await backend.write('other/3', bytes('3'));
      final keys = (await listAll(backend, 'd/')).map((o) => o.key).toSet();
      expect(keys, {'d/1', 'd/2'});
    });

    s.check('deletePrefix removes the whole subtree, nothing else', () async {
      await backend.write('x/1', bytes('1'));
      await backend.write('x/y/2', bytes('2'));
      await backend.write('keep/3', bytes('3'));
      await backend.deletePrefix('x/');
      expect(await backend.exists('x/1'), isFalse);
      expect(await backend.exists('x/y/2'), isFalse);
      expect(await backend.exists('keep/3'), isTrue);
    });
  });

  s.group('raw string-prefix contract', () {
    // Prefixes are raw string prefixes on every backend, S3-style: a
    // bare prefix crosses segment boundaries; a '/'-terminated prefix
    // scopes to the pseudo-directory. Divergence here is exactly the
    // cross-backend drift the contract exists to prevent.
    s.setUp(() async {
      await backend.write('pre/x', bytes('1'));
      await backend.write('pre2', bytes('2')); // single-segment sibling
      await backend.write('pre_old/y', bytes('3')); // partial-segment dir
      await backend.write('other/z', bytes('4'));
    });

    s.check('bare prefix matches every raw-prefixed key', () async {
      final keys = (await listAll(backend, 'pre')).map((o) => o.key).toSet();
      expect(keys, {'pre/x', 'pre2', 'pre_old/y'});
    });

    s.check('slash-terminated prefix scopes to the pseudo-directory', () async {
      final keys = (await listAll(backend, 'pre/')).map((o) => o.key).toSet();
      expect(keys, {'pre/x'});
    });

    s.check('empty prefix lists everything', () async {
      final keys = (await listAll(backend, '')).map((o) => o.key).toSet();
      expect(keys, {'pre/x', 'pre2', 'pre_old/y', 'other/z'});
    });

    s.check(
      'bare deletePrefix removes every raw match, nothing else',
      () async {
        await backend.deletePrefix('pre');
        expect(await backend.exists('pre/x'), isFalse);
        expect(await backend.exists('pre2'), isFalse);
        expect(await backend.exists('pre_old/y'), isFalse);
        expect(await backend.exists('other/z'), isTrue);
      },
    );

    s.check('slash-terminated deletePrefix removes only the subtree', () async {
      await backend.deletePrefix('pre/');
      expect(await backend.exists('pre/x'), isFalse);
      expect(await backend.exists('pre2'), isTrue);
      expect(await backend.exists('pre_old/y'), isTrue);
    });
  });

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
        await backend.write(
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
        final page = await backend.listPage(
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
        final page = await backend.listPage(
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
        final info = (await backend.head(entry.key))!;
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
        final head = (await backend.head(entry.key))!;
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
          backend,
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
        backend.listPage('', limit: 0),
        throwsA(isA<ArgumentError>()),
      );
      await expectLater(
        backend.listPage('', limit: -3),
        throwsA(isA<ArgumentError>()),
      );
    });

    s.check('a cursor the backend cannot read is an ArgumentError', () async {
      await fill();
      await expectLater(
        backend.listPage('', cursor: '!not a cursor', limit: 4),
        throwsA(isA<ArgumentError>()),
      );
    });

    s.check('an empty bucket gives no entries and no cursor', () async {
      final page = await backend.listPage('', limit: 10);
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
          await backend.delete(behind);
          await backend.delete(ahead);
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
      final host = backend.capabilities.volumes;
      if (host == null) return;
      await fill();
      const key = 'db/engine.sqlite';
      final before = (await listAll(backend, '')).map((info) => info.key);
      await host.create(key);
      await host.create(before.first);
      for (final limit in [1, 4, 100]) {
        final keys = (await walk('', limit)).map((entry) => entry.key);
        expect(keys.toSet(), before.toSet(), reason: 'limit $limit');
        expect(keys.toSet(), hasLength(keys.length), reason: 'limit $limit');
      }
      expect(
        (await listAll(backend, '')).map((info) => info.key),
        before,
        reason: 'the listing is as without volumes',
      );
    });
  });

  // ── copy ────────────────────────────────────────────────────────────
  s.group('copy', () {
    s.check('copies bytes + metadata; the source survives', () async {
      await backend.write(
        'src',
        bytes('payload'),
        const WriteOptions(contentType: 'c/t', metadata: {'m': '1'}),
      );
      await backend.copy('src', 'dst');
      expect(await backend.read('dst'), equals(bytes('payload')));
      expect(await backend.read('src'), equals(bytes('payload')));
      final info = (await backend.head('dst'))!;
      expect(info.contentType, 'c/t');
      expect(info.metadata['m'], '1');
    });

    s.check(
      'a missing source throws ObjectNotFoundError with the source key',
      () {
        expect(
          backend.copy('nope', 'dst'),
          throwsA(
            isA<ObjectNotFoundError>().having((e) => e.key, 'key', 'nope'),
          ),
        );
      },
    );

    s.check('a missing source leaves the destination as it was', () async {
      await backend.write('dst', bytes('before'));
      await expectLater(
        backend.copy('nope', 'dst'),
        throwsA(isA<ObjectNotFoundError>()),
      );
      expect(await backend.read('dst'), equals(bytes('before')));
      expect(await backend.exists('nope'), isFalse);
    });

    s.check('a missing source creates no destination', () async {
      await expectLater(
        backend.copy('nope', 'dst'),
        throwsA(isA<ObjectNotFoundError>()),
      );
      expect(await backend.exists('dst'), isFalse);
    });

    s.check('onto its own key leaves the object whole', () async {
      final data = sized(150 * 1024);
      await backend.write(
        'same',
        data,
        const WriteOptions(contentType: 'c/t', metadata: {'m': '1'}),
      );
      await backend.copy('same', 'same');
      expect(await backend.read('same'), equals(data));
      final info = (await backend.head('same'))!;
      expect(info.size, data.length);
      expect(info.contentType, 'c/t');
      expect(info.metadata['m'], '1');
      expect(await listAll(backend, ''), hasLength(1));
    });
  });

  // ── move through a scope — copy, then delete the source ─────────────
  s.group('move through a scope', () {
    late StorageScope scope;
    s.setUp(() => scope = StorageScope(backend));

    s.check('to another key leaves the destination and no source', () async {
      await scope.write(
        'from',
        bytes('payload'),
        const WriteOptions(contentType: 'c/t', metadata: {'m': '1'}),
      );
      await scope.move('from', 'to');
      expect(await scope.exists('from'), isFalse);
      expect(await scope.read('to'), equals(bytes('payload')));
      final info = (await scope.head('to'))!;
      expect(info.contentType, 'c/t');
      expect(info.metadata['m'], '1');
    });

    s.check('onto its own key leaves the object whole', () async {
      final data = sized(150 * 1024);
      await scope.write(
        'same',
        data,
        const WriteOptions(contentType: 'c/t', metadata: {'m': '1'}),
      );
      await scope.move('same', 'same');
      expect(await scope.exists('same'), isTrue);
      expect(await scope.read('same'), equals(data));
      final info = (await scope.head('same'))!;
      expect(info.contentType, 'c/t');
      expect(info.metadata['m'], '1');
    });

    s.check('a missing source throws ObjectNotFoundError', () {
      expect(
        scope.move('nope', 'to'),
        throwsA(isA<ObjectNotFoundError>().having((e) => e.key, 'key', 'nope')),
      );
    });

    s.check('a missing key onto itself throws ObjectNotFoundError', () {
      expect(
        scope.move('nope', 'nope'),
        throwsA(isA<ObjectNotFoundError>().having((e) => e.key, 'key', 'nope')),
      );
    });
  });

  // ── the mover capability — the promise of ObjectMover ────────────────
  s.group('the mover capability', () {
    /// The mover of this backend, or null when it offers none: a backend
    /// that offers none is moved by `StorageScope` with a copy and a delete,
    /// which the group above holds.
    ObjectMover? mover() => backend.capabilities.mover;

    Future<void> run(Future<void> Function(ObjectMover mover) body) async {
      final offered = mover();
      if (offered == null) {
        s.notApplicable('this backend offers no mover');
      }
      await body(offered);
    }

    s.check('moves the bytes, the content type and the metadata', () async {
      await run((mover) async {
        final data = sized(150 * 1024);
        await backend.write(
          'from',
          data,
          const WriteOptions(contentType: 'c/t', metadata: {'m': '1'}),
        );
        await mover.move('from', 'to');
        expect(await backend.read('to'), equals(data));
        final info = (await backend.head('to'))!;
        expect(info.contentType, 'c/t');
        expect(info.metadata, {'m': '1'});
        expect(info.size, data.length);
      });
    });

    s.check('keeps the time the object was written', () async {
      await run((mover) async {
        await backend.write('from', bytes('x'));
        final written = (await backend.head('from'))!.lastModified;
        // Long enough that a copy would be stamped later.
        await clockMovesOn(
          const Duration(milliseconds: 25),
          so: 'a copy stamped later would carry a later time',
        );
        await mover.move('from', 'to');
        expect((await backend.head('to'))!.lastModified, written);
      });
    });

    s.check('leaves no object at the source', () async {
      await run((mover) async {
        await backend.write('from', bytes('x'));
        await backend.write('other', bytes('y'));
        await mover.move('from', 'to');
        expect(await backend.exists('from'), isFalse);
        expect(await backend.head('from'), isNull);
        expect(
          (await listAll(backend, '')).map((o) => o.key),
          unorderedEquals(['to', 'other']),
        );
        await expectLater(
          backend.read('from'),
          throwsA(isA<ObjectNotFoundError>()),
        );
      });
    });

    s.check('replaces a destination, and its content type and metadata '
        'with it', () async {
      await run((mover) async {
        await backend.write(
          'from',
          bytes('new'),
          const WriteOptions(contentType: 'new/t', metadata: {'a': '1'}),
        );
        await backend.write(
          'to',
          bytes('old bytes'),
          const WriteOptions(contentType: 'old/t', metadata: {'b': '2'}),
        );
        await mover.move('from', 'to');
        expect(await backend.read('to'), equals(bytes('new')));
        final info = (await backend.head('to'))!;
        expect(info.contentType, 'new/t');
        expect(info.metadata, {'a': '1'});
      });
    });

    s.check('gives a destination with metadata the none of a source with '
        'none', () async {
      await run((mover) async {
        await backend.write('from', bytes('new'));
        await backend.write(
          'to',
          bytes('old'),
          const WriteOptions(contentType: 'old/t', metadata: {'b': '2'}),
        );
        await mover.move('from', 'to');
        expect(await backend.read('to'), equals(bytes('new')));
        final info = (await backend.head('to'))!;
        expect(info.contentType, isNull);
        expect(info.metadata, isEmpty);
      });
    });

    s.check('a missing source throws ObjectNotFoundError naming it, and the '
        'destination stays as it was', () async {
      await run((mover) async {
        await backend.write(
          'to',
          bytes('before'),
          const WriteOptions(contentType: 'c/t', metadata: {'m': '1'}),
        );
        await expectLater(
          mover.move('nope', 'to'),
          throwsA(
            isA<ObjectNotFoundError>().having((e) => e.key, 'key', 'nope'),
          ),
        );
        expect(await backend.read('to'), equals(bytes('before')));
        final info = (await backend.head('to'))!;
        expect(info.contentType, 'c/t');
        expect(info.metadata, {'m': '1'});
        expect(await backend.exists('nope'), isFalse);
      });
    });

    s.check('a destination below an object is a KeyConflictError, and the '
        'source stays whole', () async {
      await run((mover) async {
        await backend.write(
          'from',
          bytes('payload'),
          const WriteOptions(contentType: 'c/t', metadata: {'m': '1'}),
        );
        await backend.write('a', bytes('x'));
        await expectLater(
          mover.move('from', 'a/y'),
          throwsA(isA<KeyConflictError>()),
        );
        expect(await backend.read('from'), equals(bytes('payload')));
        final info = (await backend.head('from'))!;
        expect(info.contentType, 'c/t');
        expect(info.metadata, {'m': '1'});
        expect(await backend.exists('a/y'), isFalse);
        expect(await backend.read('a'), equals(bytes('x')));
      });
    });

    s.check('a destination that is the folder of an object is a '
        'KeyConflictError, and the source stays whole', () async {
      await run((mover) async {
        await backend.write(
          'from',
          bytes('payload'),
          const WriteOptions(contentType: 'c/t', metadata: {'m': '1'}),
        );
        await backend.write('a/x', bytes('x'));
        await expectLater(
          mover.move('from', 'a'),
          throwsA(isA<KeyConflictError>()),
        );
        expect(await backend.read('from'), equals(bytes('payload')));
        final info = (await backend.head('from'))!;
        expect(info.contentType, 'c/t');
        expect(info.metadata, {'m': '1'});
        expect(await backend.read('a/x'), equals(bytes('x')));
        expect(await backend.exists('a'), isFalse);
      });
    });

    s.check('a destination below the source is a KeyConflictError, and the '
        'source stays whole', () async {
      await run((mover) async {
        await backend.write(
          'a',
          bytes('payload'),
          const WriteOptions(contentType: 'c/t', metadata: {'m': '1'}),
        );
        await expectLater(
          mover.move('a', 'a/x'),
          throwsA(isA<KeyConflictError>()),
        );
        expect(await backend.read('a'), equals(bytes('payload')));
        final info = (await backend.head('a'))!;
        expect(info.contentType, 'c/t');
        expect(info.metadata, {'m': '1'});
        expect(await backend.exists('a/x'), isFalse);
        expect((await listAll(backend, '')).map((o) => o.key), ['a']);
      });
    });

    s.check('a destination that is the folder of the source is a '
        'KeyConflictError, and the source stays whole', () async {
      await run((mover) async {
        await backend.write(
          'a/x',
          bytes('payload'),
          const WriteOptions(contentType: 'c/t', metadata: {'m': '1'}),
        );
        await expectLater(
          mover.move('a/x', 'a'),
          throwsA(isA<KeyConflictError>()),
        );
        expect(await backend.read('a/x'), equals(bytes('payload')));
        final info = (await backend.head('a/x'))!;
        expect(info.contentType, 'c/t');
        expect(info.metadata, {'m': '1'});
        expect(await backend.exists('a'), isFalse);
        expect((await listAll(backend, '')).map((o) => o.key), ['a/x']);
      });
    });
  });

  // ── readRange ───────────────────────────────────────────────────────
  s.group('readRange', () {
    final full = sized(300 * 1024); // spans several chunks on chunked stores
    s.setUp(() => backend.write('r', full));

    s.check('reads from the start', () async {
      expect(
        await backend.readRange('r', start: 0, length: 10),
        equals(full.sublist(0, 10)),
      );
    });
    s.check('reads a mid-object slice crossing a chunk boundary', () async {
      expect(
        await backend.readRange('r', start: 60 * 1024, length: 128 * 1024),
        equals(full.sublist(60 * 1024, 60 * 1024 + 128 * 1024)),
      );
    });
    s.check('reads the tail', () async {
      expect(
        await backend.readRange('r', start: full.length - 5, length: 5),
        equals(full.sublist(full.length - 5)),
      );
    });
    s.check('an over-length read clamps to the available bytes', () async {
      expect(
        await backend.readRange('r', start: full.length - 5, length: 1000),
        equals(full.sublist(full.length - 5)),
      );
    });
  });

  // ── materialize (only where the backend can hand out a handle) ───────
  s.tagged(materializeTag, () {
    s.group('materialize', () {
      s.check('a missing key throws ObjectNotFoundError', () async {
        final handles = backend.capabilities.materializer;
        if (handles == null) {
          s.notApplicable('this backend hands out no handle');
        }
        await backend.write('present', bytes('x'));
        final handle = await handles.materialize('present');
        await handle.dispose();
        expect(
          handles.materialize('nope'),
          throwsA(isA<ObjectNotFoundError>()),
        );
      });
      s.check('materializeStream hands out a handle that no object operation '
          'sees, and stores nothing under its key', () async {
        final handles = backend.capabilities.materializer;
        if (handles == null) {
          s.notApplicable('this backend hands out no handle');
        }
        final handle = await handles.materializeStream(
          Stream.value(bytes('made')),
          key: 'made',
        );
        expect(handle.key, 'made');
        expect(await backend.exists('made'), isFalse);
        expect(
          (await listAll(backend, '')).map((o) => o.key),
          isNot(contains('made')),
        );
        await handle.dispose();
        expect(await backend.exists('made'), isFalse);
      });
    });
  });

  // ── a key is an object or a folder of objects, never both ────────────
  //
  // A store that keeps an object as a file at its key's path cannot hold
  // `a` and `a/x` together, so every backend applies that limit.
  s.group('a key is never both an object and a folder of objects', () {
    final creations = <String, Future<void> Function(String key)>{
      'write': (key) => backend.write(key, bytes('new')),
      'writeStream': (key) =>
          backend.writeStream(key, Stream.value(bytes('new'))),
      'copy': (key) => backend.copy('source', key),
    };

    Matcher conflict(String key, String conflictsWith) =>
        isA<KeyConflictError>()
            .having((e) => e.key, 'key', key)
            .having((e) => e.conflictsWith, 'conflictsWith', conflictsWith);

    s.setUp(() => backend.write('source', bytes('source')));

    for (final creation in creations.entries) {
      s.group(creation.key, () {
        s.check('refuses a key below an object, naming both', () async {
          await backend.write('a', bytes('first'));
          await expectLater(
            creation.value('a/x'),
            throwsA(conflict('a/x', 'a')),
          );
          expect(await backend.read('a'), equals(bytes('first')));
          expect(await backend.exists('a/x'), isFalse);
          expect(await listAll(backend, 'a'), hasLength(1));
        });

        s.check(
          'refuses the key of a folder of objects, naming both',
          () async {
            await backend.write('a/x', bytes('first'));
            await expectLater(
              creation.value('a'),
              throwsA(conflict('a', 'a/x')),
            );
            expect(await backend.read('a/x'), equals(bytes('first')));
            expect(await backend.exists('a'), isFalse);
            expect(await listAll(backend, 'a'), hasLength(1));
          },
        );

        s.check('names an object far below the key', () async {
          await backend.write('a/b/c/x', bytes('first'));
          await expectLater(
            creation.value('a'),
            throwsA(conflict('a', 'a/b/c/x')),
          );
        });

        s.check('names the nearest ancestor that is an object', () async {
          await backend.write('a/b', bytes('first'));
          await expectLater(
            creation.value('a/b/c/d'),
            throwsA(conflict('a/b/c/d', 'a/b')),
          );
          expect(await backend.exists('a/b/c/d'), isFalse);
        });

        s.check('accepts siblings', () async {
          await creation.value('a');
          await creation.value('a_');
          await creation.value('a.x');
          await creation.value('b/x');
          await creation.value('b/y');
          expect(await backend.exists('a'), isTrue);
          expect(await backend.exists('a_'), isTrue);
          expect(await backend.exists('a.x'), isTrue);
          expect(await backend.exists('b/x'), isTrue);
          expect(await backend.exists('b/y'), isTrue);
        });

        s.check('accepts the key below an object once it is deleted', () async {
          await backend.write('a', bytes('first'));
          await backend.delete('a');
          await creation.value('a/x');
          expect(await backend.exists('a/x'), isTrue);
        });

        s.check('accepts the key of a folder, and the key below an object, once the object is deleted', () async {
          await backend.write('a/b/x', bytes('first'));
          await backend.delete('a/b/x');
          await creation.value('a');
          expect(await backend.exists('a'), isTrue);
          await backend.delete('a');
          await backend.write('a/b/x', bytes('again'));
          expect(await backend.read('a/b/x'), equals(bytes('again')));
        });

        s.check('an overwrite is never a conflict', () async {
          await creation.value('a');
          await creation.value('a');
          await creation.value('b/x');
          await creation.value('b/x');
          expect(await backend.exists('a'), isTrue);
          expect(await backend.exists('b/x'), isTrue);
        });
      });
    }

    s.check('a refused write leaves the objects as they were', () async {
      await backend.write(
        'a',
        bytes('first'),
        const WriteOptions(contentType: 'c/t', metadata: {'m': '1'}),
      );
      await backend.write('d/x', bytes('second'));
      await expectLater(
        backend.write(
          'a/x',
          bytes('new'),
          const WriteOptions(metadata: {'n': '2'}),
        ),
        throwsA(isA<KeyConflictError>()),
      );
      await expectLater(
        backend.write(
          'd',
          bytes('new'),
          const WriteOptions(metadata: {'n': '2'}),
        ),
        throwsA(isA<KeyConflictError>()),
      );
      final a = (await backend.head('a'))!;
      expect(a.contentType, 'c/t');
      expect(a.metadata, {'m': '1'});
      expect(await backend.read('a'), equals(bytes('first')));
      expect(await backend.read('d/x'), equals(bytes('second')));
      expect(await backend.exists('d'), isFalse);
      expect(
        [for (final info in await listAll(backend, '')) info.key]..sort(),
        ['a', 'd/x', 'source'],
      );
    });
  });

  // ── dispose lifecycle ────────────────────────────────────────────────
  s.group('dispose', () {
    s.check('is idempotent', () async {
      await backend.dispose();
      await backend.dispose();
    });

    s.check('every operation throws StateError afterwards', () async {
      await backend.write('d', bytes('x'));
      await backend.dispose();
      expect(() => backend.write('d', bytes('y')), throwsStateError);
      expect(() => backend.read('d'), throwsStateError);
      expect(backend.readStream('d').toList, throwsStateError);
      expect(
        () => backend.readRange('d', start: 0, length: 1),
        throwsStateError,
      );
      expect(() => backend.head('d'), throwsStateError);
      expect(() => backend.exists('d'), throwsStateError);
      expect(() => backend.delete('d'), throwsStateError);
      expect(() => backend.deletePrefix(''), throwsStateError);
      expect(() => listAll(backend, ''), throwsStateError);
      expect(() => backend.listPage('', limit: 1), throwsStateError);
      expect(() => backend.copy('d', 'e'), throwsStateError);
      expect(() => backend.replaceMetadata('d'), throwsStateError);
      final handles = backend.capabilities.materializer;
      if (handles != null) {
        expect(() => handles.materialize('d'), throwsStateError);
      }
    });
  });

  _spellingChecks(s, () => backend);
}

/// The checks that keys differing only in letter case are different objects,
/// and that names a file system treats specially (a device name, the marker of
/// another object's metadata, a segment of 300 characters) are ordinary keys.
/// [backend] gives the backend of the running check.
void _spellingChecks(Suite s, StorageBackend Function() backend) {
  final expect = s.expect;

  Uint8List bytesOf(String text) => Uint8List.fromList(utf8.encode(text));

  Future<Set<String>> keysUnder(String prefix) async =>
      (await listAll(backend(), prefix)).map((o) => o.key).toSet();

  /// Writes each key of [keys] with its own bytes, content type and metadata:
  /// key `i` holds `body i`, the content type `type/i` and the metadata `n`
  /// `i`.
  Future<void> writeEach(List<String> keys) async {
    for (var i = 0; i < keys.length; i++) {
      await backend().write(
        keys[i],
        bytesOf('body $i'),
        WriteOptions(contentType: 'type/$i', metadata: {'n': '$i'}),
      );
    }
  }

  /// Who a read of [key] answered with [got], when it is not [key]'s own: the
  /// key of [keys] whose bytes [got] holds, named in the reason.
  String answerOf(List<String> keys, String key, Uint8List got) {
    final text = utf8.decode(got, allowMalformed: true);
    final twins = [
      for (final other in keys)
        if (other != key && text == 'body ${keys.indexOf(other)}') other,
    ];
    final who = twins.isEmpty
        ? 'bytes that no key of this group holds'
        : '`${twins.first}`';
    return 'this store answers $who for `$key`: give each key a name of its '
        'own, or compare keys byte for byte';
  }

  /// Checks that the key `keys[i]` still holds what [writeEach] wrote, by its
  /// bytes, content type, metadata and size. [why] replaces the reason when
  /// it is given.
  Future<void> expectOwn(List<String> keys, int i, {String? why}) async {
    final key = keys[i];
    if (!await backend().exists(key)) {
      fail(
        why ??
            'this store lost `$key`: give each key a name of its own, or '
                'compare keys byte for byte',
      );
    }
    final got = await backend().read(key);
    expect(
      got,
      equals(bytesOf('body $i')),
      reason: why ?? answerOf(keys, key, got),
    );
    final info = await backend().head(key);
    final metadataReason =
        why ??
        'this store gives `$key` the content type or metadata of another key: '
            'give each key a name of its own, or compare keys byte for byte';
    expect(info?.contentType, 'type/$i', reason: metadataReason);
    expect(info?.metadata, equals({'n': '$i'}), reason: metadataReason);
    expect(info?.size, 'body $i'.length, reason: metadataReason);
  }

  /// The checks of a group of keys that differ only in letter case. [prefixes]
  /// maps each raw prefix to the keys it must list. [deleted] is deleted, and
  /// [copy] and [move] are a source and a destination that is a letter-case
  /// twin of an existing key. [removedBy] is a raw prefix that removes
  /// [removed], and leaves every other key whole.
  void caseGroup({
    required List<String> keys,
    required Map<String, List<String>> prefixes,
    required String deleted,
    required (String, String) copy,
    required (String, String) move,
    required String removedBy,
    required List<String> removed,
  }) {
    final label = keys.join(', ');
    s.group('keys that differ only in letter case: $label', () {
      s.check('each of $label keeps its own bytes, content type, metadata and '
          'size', () async {
        await writeEach(keys);
        for (var i = 0; i < keys.length; i++) {
          await expectOwn(keys, i);
        }
      });

      s.check('a prefix lists only the keys of its own letter case, $label', () async {
        await writeEach(keys);
        for (final entry in prefixes.entries) {
          expect(
            await keysUnder(entry.key),
            entry.value.toSet(),
            reason:
                'this store lists other keys under `${entry.key}`: a prefix '
                'is matched byte for byte, so give each key a name of its own, '
                'or compare keys byte for byte',
          );
        }
      });

      s.check('deleting $deleted leaves its twins whole, $label', () async {
        await writeEach(keys);
        await backend().delete(deleted);
        expect(
          await backend().exists(deleted),
          isFalse,
          reason: 'this store keeps `$deleted` after its delete',
        );
        for (var i = 0; i < keys.length; i++) {
          if (keys[i] == deleted) continue;
          await expectOwn(
            keys,
            i,
            why:
                'this store lost `${keys[i]}` when `$deleted` was deleted: give '
                'each key a name of its own, or compare keys byte for byte',
          );
        }
      });

      s.check('a copy beside ${copy.$2} leaves $label whole', () async {
        await writeEach(keys);
        await backend().copy(copy.$1, copy.$2);
        final source = keys.indexOf(copy.$1);
        final copied = await backend().read(copy.$2);
        expect(
          copied,
          equals(bytesOf('body $source')),
          reason: answerOf(keys, copy.$2, copied),
        );
        for (var i = 0; i < keys.length; i++) {
          await expectOwn(keys, i);
        }
      });

      s.check('a move beside ${move.$2} leaves the destination whole and no '
          'source, $label', () async {
        final mover = backend().capabilities.mover;
        if (mover == null) {
          s.notApplicable('this backend offers no mover');
        }
        await writeEach(keys);
        await mover.move(move.$1, move.$2);
        expect(
          await backend().exists(move.$1),
          isFalse,
          reason: 'this store keeps `${move.$1}` after its move',
        );
        final source = keys.indexOf(move.$1);
        final moved = await backend().read(move.$2);
        expect(
          moved,
          equals(bytesOf('body $source')),
          reason: answerOf(keys, move.$2, moved),
        );
        for (var i = 0; i < keys.length; i++) {
          if (keys[i] == move.$1) continue;
          await expectOwn(keys, i);
        }
      });

      s.check('deletePrefix of $removedBy removes ${removed.join(', ')} and '
          'nothing else, $label', () async {
        await writeEach(keys);
        await backend().deletePrefix(removedBy);
        for (var i = 0; i < keys.length; i++) {
          if (removed.contains(keys[i])) {
            expect(
              await backend().exists(keys[i]),
              isFalse,
              reason:
                  'this store keeps `${keys[i]}` after deletePrefix of '
                  '`$removedBy`',
            );
          } else {
            await expectOwn(
              keys,
              i,
              why:
                  'this store lost `${keys[i]}` to deletePrefix of `$removedBy`, '
                  'a prefix that differs from it in letter case: prefixes are '
                  'matched byte for byte',
            );
          }
        }
      });
    });
  }

  caseGroup(
    keys: const ['aA', 'aa', 'AA'],
    prefixes: const {
      'a': ['aA', 'aa'],
      'AA': ['AA'],
    },
    deleted: 'aa',
    copy: ('aA', 'Aa'),
    move: ('AA', 'Aa'),
    removedBy: 'aa',
    removed: const ['aa'],
  );

  caseGroup(
    keys: const ['Photos/x', 'photos/y', 'photos/X'],
    prefixes: const {
      'photos/': ['photos/y', 'photos/X'],
      'Photos/': ['Photos/x'],
    },
    deleted: 'photos/y',
    copy: ('photos/X', 'Photos/y'),
    move: ('Photos/x', 'Photos/Y'),
    removedBy: 'photos/',
    removed: const ['photos/y', 'photos/X'],
  );

  /// The checks of keys a file system treats specially: each keeps its own
  /// bytes and listing, and a delete of one leaves the others whole. [why]
  /// names what the store must keep apart.
  void specialGroup({
    required String name,
    required List<String> keys,
    required String listPrefix,
    required List<String> listed,
    required String deleted,
    required String why,
  }) {
    s.group('names a file system treats specially: $name', () {
      s.check('each key keeps its own bytes, content type, metadata and size, '
          '$name', () async {
        await writeEach(keys);
        for (var i = 0; i < keys.length; i++) {
          await expectOwn(
            keys,
            i,
            why:
                'this store does not keep `${keys[i]}` '
                'as an ordinary key: $why',
          );
        }
      });

      s.check('a prefix lists its keys once, and no other, $name', () async {
        await writeEach(keys);
        expect(
          await keysUnder(listPrefix),
          listed.toSet(),
          reason: 'this store lists the wrong keys under `$listPrefix`: $why',
        );
      });

      s.check('a delete of one key leaves the rest whole, $name', () async {
        await writeEach(keys);
        await backend().delete(deleted);
        for (var i = 0; i < keys.length; i++) {
          if (keys[i] == deleted) continue;
          await expectOwn(
            keys,
            i,
            why:
                'this store lost `${keys[i]}` when `$deleted` was deleted: '
                '$why',
          );
        }
      });
    });
  }

  specialGroup(
    name: 'a name that is the marker of another object\'s metadata',
    keys: const ['x', 'x.META.JSON'],
    listPrefix: 'x',
    listed: const ['x', 'x.META.JSON'],
    deleted: 'x',
    why:
        'a name the store writes beside another object (the metadata of `x`) '
        'is not free for a key of its own',
  );

  specialGroup(
    name: 'device and reserved names',
    keys: const ['con', 'aux.txt', 'NUL', 'end.', 'end'],
    listPrefix: 'end',
    listed: const ['end.', 'end'],
    deleted: 'end.',
    why:
        'a file system reserves a device name, or treats a trailing dot as '
        'part of the name, so the store must give such a key a name of its own',
  );

  final long = 'l' * 300;
  final longTwin = '${'l' * 299}m';
  specialGroup(
    name: 'a segment of 300 characters',
    keys: [long, longTwin],
    listPrefix: 'l' * 299,
    listed: [long, longTwin],
    deleted: long,
    why:
        'a file name is limited to 255 bytes, so the store must give a '
        'segment of 300 characters a name of its own',
  );
}
