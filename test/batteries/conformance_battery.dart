import 'dart:convert';
import 'dart:typed_data';

import 'package:cellar/cellar_lowlevel.dart';
import 'package:test/test.dart';

/// The [StorageBackend] contract, as an executable specification.
///
/// Every backend cellar ships — Local, IndexedDb, Chunked, Encrypted, plus
/// any custom [StorageBackend] — must pass this suite identically. That
/// uniformity is the entire point of the interface: `on FileNotFoundError`,
/// prefix listing, metadata round-trips, and range reads must mean the same
/// thing on every substrate. Divergence is a bug in the backend, not a reason
/// to loosen the contract.
///
/// Invoke once per backend from a test file (see `conformance_test.dart` for
/// the VM backends and the web runner for IndexedDb).
///
/// [create] must return a fresh, empty backend for each test. [supportsMaterialize]
/// gates the platform-handle cases: an in-memory store and a bare
/// [ChunkedBackend] have no filesystem path or Blob URL to hand out, so they
/// pass `false`.
void runStorageBackendConformance(
  String label, {
  required StorageBackend Function() create,
  bool supportsMaterialize = false,
}) {
  group('StorageBackend conformance — $label', () {
    late StorageBackend backend;
    setUp(() => backend = create());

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
    group('round-trip', () {
      test('write then read returns the same bytes', () async {
        final data = bytes('hello world');
        await backend.write('a/b', data);
        expect(await backend.read('a/b'), equals(data));
      });

      test('empty object round-trips', () async {
        await backend.write('empty', Uint8List(0));
        expect(await backend.read('empty'), isEmpty);
        expect((await backend.head('empty'))!.size, 0);
      });

      test('multi-chunk object round-trips (200 KiB)', () async {
        final data = sized(200 * 1024);
        await backend.write('big', data);
        expect(await backend.read('big'), equals(data));
        expect((await backend.head('big'))!.size, data.length);
      });

      test('writeStream then readStream returns the same bytes', () async {
        final data = sized(200 * 1024);
        await backend.writeStream('s', Stream<List<int>>.value(data));
        expect(await drain(backend.readStream('s')), equals(data));
      });

      test('overwrite replaces the prior content', () async {
        await backend.write('k', bytes('first'));
        await backend.write('k', bytes('second'));
        expect(await backend.read('k'), equals(bytes('second')));
      });
    });

    // ── Concurrency + cancellation ──────────────────────────────────────
    group('concurrent and cancelled operations', () {
      test('parallel writes to distinct keys all land intact', () async {
        await Future.wait([
          for (var i = 0; i < 8; i++)
            backend.write('par/$i', sized(10 * 1024 + i)),
        ]);
        for (var i = 0; i < 8; i++) {
          expect(await backend.read('par/$i'), equals(sized(10 * 1024 + i)));
        }
      });

      test('cancelling a readStream mid-flight corrupts nothing', () async {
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
    group('failed writeStream', () {
      Stream<List<int>> failingSource() async* {
        // Enough bytes to cross chunk boundaries on chunked stores.
        yield sized(100 * 1024);
        yield sized(60 * 1024);
        throw StateError('source died mid-stream');
      }

      test('leaves the previous object fully intact', () async {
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

      test('leaves no readable object on a failed first write', () async {
        await expectLater(
          backend.writeStream('fresh', failingSource()),
          throwsA(anything),
        );
        expect(await backend.exists('fresh'), isFalse);
        expect(await backend.head('fresh'), isNull);
      });
    });

    // ── Typed errors on a missing key ───────────────────────────────────
    group('missing key', () {
      test('read throws FileNotFoundError', () {
        expect(backend.read('nope'), throwsA(isA<FileNotFoundError>()));
      });
      test('readStream throws FileNotFoundError', () {
        expect(
          drain(backend.readStream('nope')),
          throwsA(isA<FileNotFoundError>()),
        );
      });
      test('readRange throws FileNotFoundError', () {
        expect(
          backend.readRange('nope', start: 0, length: 1),
          throwsA(isA<FileNotFoundError>()),
        );
      });
      test('head returns null', () async {
        expect(await backend.head('nope'), isNull);
      });
      test('exists returns false', () async {
        expect(await backend.exists('nope'), isFalse);
      });
      test('delete of a missing key is a no-op', () async {
        await backend.delete('nope'); // must not throw
      });
    });

    // ── Metadata contract ───────────────────────────────────────────────
    group('metadata', () {
      test('head reports every non-null contract field', () async {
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

      test('contentType + metadata round-trip through list', () async {
        await backend.write(
          'p/1',
          bytes('a'),
          const WriteOptions(contentType: 'image/png', metadata: {'tag': 't'}),
        );
        final info = (await backend.list(
          'p/',
        )).firstWhere((o) => o.key == 'p/1');
        expect(info.contentType, 'image/png');
        expect(info.metadata['tag'], 't');
      });

      test('exists is true after write, false after delete', () async {
        await backend.write('e', bytes('x'));
        expect(await backend.exists('e'), isTrue);
        await backend.delete('e');
        expect(await backend.exists('e'), isFalse);
        expect(await backend.head('e'), isNull);
      });
    });

    // ── updateMetadata — replace semantics ──────────────────────────────
    group('updateMetadata', () {
      test('replaces contentType + metadata and leaves bytes intact', () async {
        await backend.write(
          'u',
          bytes('body'),
          const WriteOptions(contentType: 'a/a', metadata: {'old': '1'}),
        );
        await backend.updateMetadata(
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
          reason: 'updateMetadata replaces, it does not merge',
        );
        expect(
          await backend.read('u'),
          equals(bytes('body')),
          reason: 'updateMetadata must not touch the object bytes',
        );
        // The bytes must stay reachable through EVERY read path after a
        // metadata update — on encrypted backends this catches an internal
        // flag being wiped, which would make readStream/head see ciphertext.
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
      });

      test('does not move lastModified: age is the age of the bytes', () async {
        await backend.write('u', bytes('body'));
        final before = (await backend.head('u'))!.lastModified;
        // The clocks differ by backend (milliseconds, file-system ticks), so
        // the wait is real time, long enough to move every one of them.
        await Future<void>.delayed(const Duration(milliseconds: 50));

        await backend.updateMetadata('u', metadata: {'a': '1'});

        expect((await backend.head('u'))!.lastModified, before);
        final listed = (await backend.list(
          '',
        )).singleWhere((i) => i.key == 'u');
        expect(listed.lastModified, before);
      });

      test(
        'a missing key throws FileNotFoundError and creates nothing',
        () async {
          await expectLater(
            backend.updateMetadata('missing', contentType: 'a/a'),
            throwsA(isA<FileNotFoundError>()),
          );
          expect(await backend.head('missing'), isNull);
          expect(await backend.list(''), isEmpty);
        },
      );
    });

    // ── list + deletePrefix — RAW string-prefix contract (S3-style) ─────
    group('list and deletePrefix', () {
      test('list returns exactly the objects under a prefix', () async {
        await backend.write('d/1', bytes('1'));
        await backend.write('d/2', bytes('2'));
        await backend.write('other/3', bytes('3'));
        final keys = (await backend.list('d/')).map((o) => o.key).toSet();
        expect(keys, {'d/1', 'd/2'});
      });

      test('deletePrefix removes the whole subtree, nothing else', () async {
        await backend.write('x/1', bytes('1'));
        await backend.write('x/y/2', bytes('2'));
        await backend.write('keep/3', bytes('3'));
        await backend.deletePrefix('x/');
        expect(await backend.exists('x/1'), isFalse);
        expect(await backend.exists('x/y/2'), isFalse);
        expect(await backend.exists('keep/3'), isTrue);
      });
    });

    group('raw string-prefix contract', () {
      // Prefixes are raw string prefixes on every backend, S3-style: a
      // bare prefix crosses segment boundaries; a '/'-terminated prefix
      // scopes to the pseudo-directory. Divergence here is exactly the
      // cross-backend drift the contract exists to prevent.
      setUp(() async {
        await backend.write('pre/x', bytes('1'));
        await backend.write('pre2', bytes('2')); // single-segment sibling
        await backend.write('pre_old/y', bytes('3')); // partial-segment dir
        await backend.write('other/z', bytes('4'));
      });

      test('bare prefix matches every raw-prefixed key', () async {
        final keys = (await backend.list('pre')).map((o) => o.key).toSet();
        expect(keys, {'pre/x', 'pre2', 'pre_old/y'});
      });

      test('slash-terminated prefix scopes to the pseudo-directory', () async {
        final keys = (await backend.list('pre/')).map((o) => o.key).toSet();
        expect(keys, {'pre/x'});
      });

      test('empty prefix lists everything', () async {
        final keys = (await backend.list('')).map((o) => o.key).toSet();
        expect(keys, {'pre/x', 'pre2', 'pre_old/y', 'other/z'});
      });

      test('bare deletePrefix removes every raw match, nothing else', () async {
        await backend.deletePrefix('pre');
        expect(await backend.exists('pre/x'), isFalse);
        expect(await backend.exists('pre2'), isFalse);
        expect(await backend.exists('pre_old/y'), isFalse);
        expect(await backend.exists('other/z'), isTrue);
      });

      test('slash-terminated deletePrefix removes only the subtree', () async {
        await backend.deletePrefix('pre/');
        expect(await backend.exists('pre/x'), isFalse);
        expect(await backend.exists('pre2'), isTrue);
        expect(await backend.exists('pre_old/y'), isTrue);
      });
    });

    // ── listPage — a listing walked a page at a time ────────────────────
    group('listPage', () {
      // Keys chosen to trap an ordering assumption. `a`, `a_` and `a___z`
      // are the keys whose chunk records (`a__manifest`, `a___manifest`)
      // sort the other way round from the keys themselves; the siblings of
      // the folders `b`, `dir` and `dir/sub` sort on both sides of the `/`
      // that opens the folder, and a folder's names do not sort the way full
      // keys do. A key and a folder of one name cannot share a filesystem,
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

      test('the fixture holds 25 keys in three folder depths', () {
        expect(trapKeys.toSet(), hasLength(25));
        expect(trapKeys.map((key) => key.split('/').length).toSet(), {
          1,
          2,
          3,
          4,
        });
      });

      for (final limit in [1, 4, 7, 100]) {
        test(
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

      test('an entry agrees with head for the same object', () async {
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

      test('a prefix narrows a walk to the keys list returns', () async {
        await fill();
        // `a__g` also begins the chunk records of `a`; `a__man` ends inside
        // the chunk layer's suffix and names no object; `dir/` ends in `/`.
        for (final prefix in ['', 'a_', 'a__g', 'a__man', 'dir/', 'b']) {
          final listed = (await backend.list(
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

      test('a limit below one is an ArgumentError', () async {
        await expectLater(
          backend.listPage('', limit: 0),
          throwsA(isA<ArgumentError>()),
        );
        await expectLater(
          backend.listPage('', limit: -3),
          throwsA(isA<ArgumentError>()),
        );
      });

      test('a cursor the backend cannot read is an ArgumentError', () async {
        await fill();
        await expectLater(
          backend.listPage('', cursor: '!not a cursor', limit: 4),
          throwsA(isA<ArgumentError>()),
        );
      });

      test('an empty bucket gives no entries and no cursor', () async {
        final page = await backend.listPage('', limit: 10);
        expect(page.entries, isEmpty);
        expect(page.cursor, isNull);
        expect(await walk('nothing/here', 3), isEmpty);
      });

      test('a key deleted between two pages breaks no walk', () async {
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

      test(
        'a database file is returned once where the stack hosts it',
        () async {
          final host = backend.capabilities.databaseFiles;
          if (host == null) return;
          await fill();
          const key = 'db/engine.sqlite';
          final file = await host.databaseFile(key);
          // On a filesystem the engine's file is a file at the key's path.
          if (file is DatabaseFilePath) {
            await backend.write(key, sized(32));
          }
          for (final limit in [1, 4, 100]) {
            final keys = (await walk('', limit)).map((entry) => entry.key);
            expect(
              keys.where((candidate) => candidate == key),
              hasLength(1),
              reason: 'limit $limit',
            );
            expect(
              keys.toSet(),
              hasLength(keys.length),
              reason: 'limit $limit',
            );
          }
          final listed = (await backend.list('')).map((info) => info.key);
          final walked = (await walk('', 4)).map((entry) => entry.key);
          expect(walked.toSet(), listed.toSet());
        },
      );
    });

    // ── copy ────────────────────────────────────────────────────────────
    group('copy', () {
      test('copies bytes + metadata; the source survives', () async {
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

      test('a missing source throws FileNotFoundError with the source key', () {
        expect(
          backend.copy('nope', 'dst'),
          throwsA(isA<FileNotFoundError>().having((e) => e.key, 'key', 'nope')),
        );
      });

      test('a missing source leaves the destination as it was', () async {
        await backend.write('dst', bytes('before'));
        await expectLater(
          backend.copy('nope', 'dst'),
          throwsA(isA<FileNotFoundError>()),
        );
        expect(await backend.read('dst'), equals(bytes('before')));
        expect(await backend.exists('nope'), isFalse);
      });

      test('a missing source creates no destination', () async {
        await expectLater(
          backend.copy('nope', 'dst'),
          throwsA(isA<FileNotFoundError>()),
        );
        expect(await backend.exists('dst'), isFalse);
      });

      test('onto its own key leaves the object whole', () async {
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
        expect(await backend.list(''), hasLength(1));
      });
    });

    // ── move through a scope — copy, then delete the source ─────────────
    group('move through a scope', () {
      late StorageScope scope;
      setUp(() => scope = StorageScope(backend));

      test('to another key leaves the destination and no source', () async {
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

      test('onto its own key leaves the object whole', () async {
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

      test('a missing source throws FileNotFoundError', () {
        expect(
          scope.move('nope', 'to'),
          throwsA(isA<FileNotFoundError>().having((e) => e.key, 'key', 'nope')),
        );
      });

      test('a missing key onto itself throws FileNotFoundError', () {
        expect(
          scope.move('nope', 'nope'),
          throwsA(isA<FileNotFoundError>().having((e) => e.key, 'key', 'nope')),
        );
      });
    });

    // ── the move capability — the promise of ObjectMover ────────────────
    group('the move capability', () {
      /// The mover of this backend, or null when it offers none: a backend
      /// that offers none is moved by `StorageScope` with a copy and a delete,
      /// which the group above holds.
      ObjectMover? mover() => backend.capabilities.move;

      Future<void> run(Future<void> Function(ObjectMover mover) body) async {
        final offered = mover();
        if (offered == null) {
          markTestSkipped('this backend offers no mover');
          return;
        }
        await body(offered);
      }

      test('moves the bytes, the content type and the metadata', () async {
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

      test('keeps the time the object was written', () async {
        await run((mover) async {
          await backend.write('from', bytes('x'));
          final written = (await backend.head('from'))!.lastModified;
          // Long enough that a copy would be stamped later.
          await Future<void>.delayed(const Duration(milliseconds: 25));
          await mover.move('from', 'to');
          expect((await backend.head('to'))!.lastModified, written);
        });
      });

      test('leaves no object at the source', () async {
        await run((mover) async {
          await backend.write('from', bytes('x'));
          await backend.write('other', bytes('y'));
          await mover.move('from', 'to');
          expect(await backend.exists('from'), isFalse);
          expect(await backend.head('from'), isNull);
          expect(
            (await backend.list('')).map((o) => o.key),
            unorderedEquals(['to', 'other']),
          );
          await expectLater(
            backend.read('from'),
            throwsA(isA<FileNotFoundError>()),
          );
        });
      });

      test('replaces a destination, and its content type and metadata '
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

      test('gives a destination with metadata the none of a source with '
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

      test('a missing source throws FileNotFoundError naming it, and the '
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
              isA<FileNotFoundError>().having((e) => e.key, 'key', 'nope'),
            ),
          );
          expect(await backend.read('to'), equals(bytes('before')));
          final info = (await backend.head('to'))!;
          expect(info.contentType, 'c/t');
          expect(info.metadata, {'m': '1'});
          expect(await backend.exists('nope'), isFalse);
        });
      });

      test('a destination below an object is a KeyConflictError, and the '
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

      test('a destination that is the folder of an object is a '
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

      test('a destination below the source is a KeyConflictError, and the '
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
          expect((await backend.list('')).map((o) => o.key), ['a']);
        });
      });

      test('a destination that is the folder of the source is a '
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
          expect((await backend.list('')).map((o) => o.key), ['a/x']);
        });
      });
    });

    // ── readRange ───────────────────────────────────────────────────────
    group('readRange', () {
      final full = sized(300 * 1024); // spans several chunks on chunked stores
      setUp(() => backend.write('r', full));

      test('reads from the start', () async {
        expect(
          await backend.readRange('r', start: 0, length: 10),
          equals(full.sublist(0, 10)),
        );
      });
      test('reads a mid-file slice crossing a chunk boundary', () async {
        expect(
          await backend.readRange('r', start: 60 * 1024, length: 128 * 1024),
          equals(full.sublist(60 * 1024, 60 * 1024 + 128 * 1024)),
        );
      });
      test('reads the tail', () async {
        expect(
          await backend.readRange('r', start: full.length - 5, length: 5),
          equals(full.sublist(full.length - 5)),
        );
      });
      test('an over-length read clamps to the available bytes', () async {
        expect(
          await backend.readRange('r', start: full.length - 5, length: 1000),
          equals(full.sublist(full.length - 5)),
        );
      });
    });

    // ── materialize (only where the backend can hand out a handle) ───────
    if (supportsMaterialize) {
      group('materialize', () {
        test('a missing key throws FileNotFoundError', () {
          expect(
            backend.materialize('nope'),
            throwsA(isA<FileNotFoundError>()),
          );
        });
      });
    }

    // ── a key is an object or a folder of objects, never both ────────────
    //
    // A store that keeps an object as a file at its key's path cannot hold
    // `a` and `a/x` together, so every backend applies that limit.
    group('a key is never both an object and a folder of objects', () {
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

      setUp(() => backend.write('source', bytes('source')));

      for (final creation in creations.entries) {
        group(creation.key, () {
          test('refuses a key below an object, naming both', () async {
            await backend.write('a', bytes('first'));
            await expectLater(
              creation.value('a/x'),
              throwsA(conflict('a/x', 'a')),
            );
            expect(await backend.read('a'), equals(bytes('first')));
            expect(await backend.exists('a/x'), isFalse);
            expect(await backend.list('a'), hasLength(1));
          });

          test('refuses the key of a folder of objects, naming both', () async {
            await backend.write('a/x', bytes('first'));
            await expectLater(
              creation.value('a'),
              throwsA(conflict('a', 'a/x')),
            );
            expect(await backend.read('a/x'), equals(bytes('first')));
            expect(await backend.exists('a'), isFalse);
            expect(await backend.list('a'), hasLength(1));
          });

          test('names an object far below the key', () async {
            await backend.write('a/b/c/x', bytes('first'));
            await expectLater(
              creation.value('a'),
              throwsA(conflict('a', 'a/b/c/x')),
            );
          });

          test('names the nearest ancestor that is an object', () async {
            await backend.write('a/b', bytes('first'));
            await expectLater(
              creation.value('a/b/c/d'),
              throwsA(conflict('a/b/c/d', 'a/b')),
            );
            expect(await backend.exists('a/b/c/d'), isFalse);
          });

          test('accepts siblings', () async {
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

          test('accepts the key below an object once it is deleted', () async {
            await backend.write('a', bytes('first'));
            await backend.delete('a');
            await creation.value('a/x');
            expect(await backend.exists('a/x'), isTrue);
          });

          test(
            'accepts the key of a folder once its objects are deleted',
            () async {
              await backend.write('a/b/x', bytes('first'));
              await backend.delete('a/b/x');
              await creation.value('a');
              expect(await backend.exists('a'), isTrue);
              await backend.delete('a');
              await backend.write('a/b/x', bytes('again'));
              expect(await backend.read('a/b/x'), equals(bytes('again')));
            },
          );

          test('an overwrite is never a conflict', () async {
            await creation.value('a');
            await creation.value('a');
            await creation.value('b/x');
            await creation.value('b/x');
            expect(await backend.exists('a'), isTrue);
            expect(await backend.exists('b/x'), isTrue);
          });
        });
      }

      test('a refused write leaves the objects as they were', () async {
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
        expect([for (final info in await backend.list('')) info.key]..sort(), [
          'a',
          'd/x',
          'source',
        ]);
      });
    });

    // ── dispose lifecycle ────────────────────────────────────────────────
    group('dispose', () {
      test('is idempotent', () async {
        await backend.dispose();
        await backend.dispose();
      });

      test('every operation throws StateError afterwards', () async {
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
        expect(() => backend.list(''), throwsStateError);
        expect(() => backend.listPage('', limit: 1), throwsStateError);
        expect(() => backend.copy('d', 'e'), throwsStateError);
        expect(() => backend.updateMetadata('d'), throwsStateError);
        expect(() => backend.materialize('d'), throwsStateError);
      });
    });
  });
}
