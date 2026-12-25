/// What a listing costs the disk, counted through the port: a page asks about
/// the entries it returns and nothing else, a resumed walk skips the folders
/// before its cursor, and `list` reads many objects' metadata at once.
library;

import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/contract/list_page.dart';
import 'package:cellar/src/contract/write_options.dart';
import 'package:cellar/src/rules/key_validation.dart';
import 'package:cellar/src/testing/kit/list_all.dart';
import 'package:test/test.dart';

import '../../harness/volatile_file_system.dart';
import 'disk_name_order.dart';

Uint8List bytes(String text) => Uint8List.fromList(text.codeUnits);

/// The base as the backend is given it, the cellar form of it for the paths
/// the battery expects, and the style of the run; set by each group's setUp.
String _storeArg = '/store';
String _store = '/store';
bool _windows = false;

/// Registers the list-page battery in the style given.
void registerFileSystemListPageTests({bool windowsStyle = false}) {
  final style = windowsStyle ? 'Windows style' : 'POSIX style';
  group('list pages, $style', () {
    setUp(() {
      _storeArg = windowsStyle ? r'C:\Users\x\store' : '/store';
      _store = windowsStyle ? 'C:/Users/x/store' : '/store';
      _windows = windowsStyle;
    });
    _listPageTests();
  });
}

void _listPageTests() {
  group('a listing beside a change of the object it reads', () {
    late VolatileFileSystem disk;
    late FileSystemBackend backend;

    setUp(() async {
      disk = VolatileFileSystem(windowsStyle: _windows);
      backend = fileSystemBackendWithSeams(_storeArg, os: disk);
      for (final key in ['a', 'k', 'z']) {
        await backend.write(
          key,
          bytes('old-$key'),
          const WriteOptions(metadata: {'v': '1'}),
        );
      }
    });

    /// Replaces the sidecar of `k` at each stat of it, so the listing's own
    /// read of the pair gives up, and runs [then] before the read of `k` under
    /// its stripe.
    Future<void> contend(Future<void> Function() then) async {
      final sidecar = '$_store/k$sidecarSuffix';
      // The sidecar of `a` describes another body, so its time is read.
      final weak = await disk.readFile('$_store/a$sidecarSuffix');
      await disk.writeFile(sidecar, weak);
      var rounds = 0;
      late Future<void> Function(String path) step;
      step = (path) async {
        disk.beforeStat = step;
        if (path == sidecar) {
          rounds++;
          await disk.writeFile(
            sidecar,
            Uint8List.fromList([...weak, for (var i = 0; i < rounds; i++) 32]),
          );
        } else if (path == '$_store/k' && rounds >= 3) {
          disk.beforeStat = null;
          await then();
        }
      };
      disk.beforeStat = step;
    }

    Future<List<ObjectEntry>> listed(String how) async => how == 'listPage'
        ? (await backend.listPage('', limit: 9, withInfo: true)).entries
        : await backend.walk('', withInfo: true).toList();

    for (final how in ['listPage', 'walk']) {
      test('$how leaves out an object that goes before it is read under its '
          'lock', () async {
        var ran = false;
        await contend(() async {
          ran = true;
          await disk.deleteFile('$_store/k');
          await disk.deleteFile('$_store/k$sidecarSuffix');
        });
        final entries = await listed(how);
        expect(ran, isTrue);
        expect(entries.map((entry) => entry.key), ['a', 'z']);
        expect(entries.map((entry) => entry.info), everyElement(isNotNull));
      });

      test('$how keeps the entry, with a null info, of an object that cannot '
          'be read under its lock', () async {
        await contend(
          () async => disk.makeUnreadable('$_store/k$sidecarSuffix'),
        );
        final entries = await listed(how);
        expect(entries.map((entry) => entry.key), ['a', 'k', 'z']);
        expect(entries[1].info, isNull);
        expect(entries[1].storedBytes, 5);
        await expectLater(backend.head('k'), throwsA(isA<ReadError>()));
      });

      test('$how gives an object replaced before it is read under its lock as '
          'one version', () async {
        await contend(
          () => disk.writeFile('$_store/k', bytes('a longer body')),
        );
        final entry = (await listed(how))[1];
        expect(entry.key, 'k');
        expect(entry.info!.size, 13);
        expect(entry.storedBytes, 13);
        expect(entry.lastModified, entry.info!.lastModified);
      });

      test('$how leaves out an object that is gone when its information cannot '
          'be read', () async {
        disk.makeUnreadable('$_store/a$sidecarSuffix');
        // The bodies of a batch are stated in order before any sidecar is read.
        late Future<void> Function(String path) step;
        step = (path) async {
          if (path != '$_store/z') {
            disk.beforeStat = step;
            return;
          }
          await disk.deleteFile('$_store/a');
        };
        disk.beforeStat = step;
        final entries = await listed(how);
        expect(entries.map((entry) => entry.key), ['k', 'z']);
      });
    }
  });

  group('listing order on the filesystem', () {
    // Names that sit around `/` in plain order: `-`, `.`, `_` and digits
    // sort before it, letters and uppercase after, and non-ASCII names
    // sort by their code units.
    const names = [
      'a',
      'a-b',
      'a.b',
      'a_b',
      'a0',
      'a/',
      'A',
      'a\u00e9',
      'a\u{1F600}',
      'b',
      'ab',
    ];

    for (final seed in [1, 2, 3]) {
      test('a walk of generated keys yields them in the order of the names on disk, seed '
          '$seed', () async {
        final disk = VolatileFileSystem(windowsStyle: _windows);
        final backend = fileSystemBackendWithSeams(_storeArg, os: disk);
        final random = Random(seed);
        final written = <String>{};
        for (var i = 0; i < 120; i++) {
          final depth = 1 + random.nextInt(3);
          final segments = [
            for (var d = 0; d < depth; d++)
              names[random.nextInt(names.length)].replaceAll('/', ''),
          ];
          final key = segments.where((s) => s.isNotEmpty).join('/');
          if (key.isEmpty) continue;
          try {
            await backend.write(key, bytes(key));
            written.add(key);
          } on KeyConflictError {
            // A key cannot be an object and a folder of objects at once.
          }
        }

        final walked = <String>[];
        String? cursor;
        do {
          final page = await backend.listPage('', cursor: cursor, limit: 7);
          walked.addAll(page.entries.map((entry) => entry.key));
          cursor = page.cursor;
        } while (cursor != null);

        final plain = written.toList()..sort(diskNameOrder);
        expect(walked, plain);
      });
    }
  });

  group('listing cost on the filesystem', () {
    late VolatileFileSystem disk;
    late FileSystemBackend backend;
    setUp(() {
      disk = VolatileFileSystem(windowsStyle: _windows);
      backend = fileSystemBackendWithSeams(_storeArg, os: disk);
    });

    /// Ten folders of ten folders of ten objects: `g00/s00/o0` to `g09/s09/o9`,
    /// every one with metadata, so every one has a sidecar. Its keys sort in
    /// the order the walk returns them.
    Future<List<String>> fillThousand() async {
      final keys = <String>[];
      for (var g = 0; g < 10; g++) {
        for (var s = 0; s < 10; s++) {
          for (var o = 0; o < 10; o++) {
            final key = 'g0$g/s0$s/o$o';
            keys.add(key);
            await backend.write(
              key,
              bytes(key),
              const WriteOptions(
                contentType: 'text/plain',
                metadata: {'k': 'v'},
              ),
            );
          }
        }
      }
      return keys;
    }

    group('listPage of 1,000 objects', () {
      late List<String> keys;
      setUp(() async {
        keys = await fillThousand();
        disk.resetCounts();
      });

      test('a sidecar that cannot be read leaves its entry with no info, and '
          'the other nine whole', () async {
        final unreadable = keys[5];
        disk.throwOnRead(
          '$_store/$unreadable$sidecarSuffix',
          const FileSystemException('denied'),
        );

        final page = await backend.listPage('', limit: 10, withInfo: true);

        expect(page.entries.map((entry) => entry.key), keys.take(10));
        expect(
          page.entries.where((entry) => entry.info == null).map((e) => e.key),
          [unreadable],
        );
        expect(page.entries.where((entry) => entry.info != null), hasLength(9));
        await expectLater(backend.head(unreadable), throwsA(isA<ReadError>()));
      });

      test('a sidecar whose reads all come back short, and so do not parse, is '
          'read whole once before it counts as none', () async {
        final key = keys[7];
        disk.shortPrefix('$_store/$key$sidecarSuffix', 3);

        final page = await backend.listPage('', limit: 10, withInfo: true);

        final entry = page.entries.singleWhere((entry) => entry.key == key);
        expect(entry.info?.metadata, {'k': 'v'});
        expect(entry.info?.contentType, 'text/plain');
      });

      test('a page of 10 stats 10 files and reads no sidecar', () async {
        final page = await backend.listPage('', limit: 10);

        expect(page.entries.map((entry) => entry.key), keys.take(10));
        expect(disk.calls['statFile'], 10);
        // The page reads the clock once, at its end (the table's one per page);
        // no sidecar is among the files read.
        expect(disk.readPaths, everyElement(endsWith('/.cellar/clock')));
        expect(disk.readPaths, hasLength(1));
        expect(disk.calls['openRead'], isNull);
        expect(disk.calls['fileExists'], isNull);
        expect(page.cursor, isNotNull);
      });

      test(
        'a page with information stats each body once and reads each sidecar '
        'once',
        () async {
          final page = await backend.listPage('', limit: 10, withInfo: true);

          expect(page.entries.map((entry) => entry.key), keys.take(10));
          // Ten bodies: one stat each. Ten sidecars, which the folder listing
          // showed: one read each, with no stat of the sidecar.
          expect(disk.calls['statFile'], 10);
          expect(disk.calls['readFilePrefix'], 10);
          // The page's one whole-file read is the clock, at its end; the
          // sidecars are read by prefix, never whole.
          expect(disk.readPaths, everyElement(endsWith('/.cellar/clock')));
          expect(disk.readPaths, hasLength(1));
          expect(disk.calls['openRead'], isNull);
          expect(page.entries.map((entry) => entry.info?.key), keys.take(10));
        },
      );

      test('a sidecar replaced between its read and its stat never gives an '
          'entry built from two sidecars', () async {
        await backend.write(
          'w/1',
          Uint8List(10),
          WriteOptions(metadata: {'v': 'old'}),
        );
        await backend.write(
          'w/2',
          Uint8List(11),
          WriteOptions(metadata: {'v': 'other'}),
        );
        await backend.write(
          'w/3',
          Uint8List(12),
          WriteOptions(metadata: {'v': 'three'}),
        );
        // w/1 (10 bytes) carries the sidecar of w/2 (11 bytes): the weak form,
        // and that sidecar's metadata. Its replace is the sidecar of w/3.
        await disk.writeFile(
          '$_store/w/1.meta.json',
          await disk.readFile('$_store/w/2.meta.json'),
        );
        final replacement = await disk.readFile('$_store/w/3.meta.json');
        late Future<void> Function(String path) replace;
        replace = (path) async {
          if (path != '$_store/w/1.meta.json') {
            disk.beforeStat = replace;
            return;
          }
          await disk.writeFile('$_store/w/1.meta.json', replacement);
        };
        disk.beforeStat = replace;

        final page = await backend.listPage('w/', limit: 1000, withInfo: true);

        final listed = page.entries
            .singleWhere((entry) => entry.key == 'w/1')
            .info!;
        final head = (await backend.head('w/1'))!;
        // The entry is the replacement's, whole: its metadata and its etag
        // both come from the sidecar that is there now.
        expect(listed.metadata, {'v': 'three'});
        expect(listed.metadata, head.metadata);
        expect(listed.etag, head.etag);
      });

      test('a sidecar longer than the prefix read is read whole, and its entry '
          'is head\'s', () async {
        await backend.write(
          'huge/1',
          Uint8List(10),
          WriteOptions(metadata: {'big': 'x' * 4500}),
        );
        final head = (await backend.head('huge/1'))!;
        disk.resetCounts();

        final page = await backend.listPage('huge/', limit: 10, withInfo: true);

        final listed = page.entries.single.info!;
        expect(listed.metadata, head.metadata);
        expect(listed.etag, head.etag);
        // One body stat; the sidecar, which is longer than 4,096 bytes, read by
        // its first 4,096 and then whole. The page also reads the clock once,
        // at its end (the table's one per page), so two whole-file reads: the
        // sidecar's and the clock's.
        expect(disk.calls['statFile'], 1);
        expect(disk.calls['readFilePrefix'], 1);
        expect(
          disk.readPaths.where((p) => p.endsWith('.meta.json')),
          hasLength(1),
        );
        expect(
          disk.readPaths.where((p) => p.endsWith('/.cellar/clock')),
          hasLength(1),
        );
        expect(disk.calls['readFile'], 2);
      });

      test('a sidecar that names another body gives the weak form, and only '
          'then is its time read', () async {
        // p/0 is 10 bytes, and p/1 to p/9 are 11: the sidecar of p/1 describes
        // p/1 only, so p/0 with it is not the body it describes.
        await backend.write(
          'p/0',
          Uint8List(10),
          const WriteOptions(metadata: {'k': '0'}),
        );
        for (var i = 1; i < 10; i++) {
          await backend.write(
            'p/$i',
            Uint8List(11),
            WriteOptions(metadata: {'k': '$i'}),
          );
        }
        final head = await backend.head('p/0');
        await disk.writeFile(
          '$_store/p/0.meta.json',
          await disk.readFile('$_store/p/1.meta.json'),
        );
        disk.resetCounts();

        final page = await backend.listPage('p/', limit: 1000, withInfo: true);

        final weak = page.entries.singleWhere((entry) => entry.key == 'p/0');
        expect(
          weak.info?.etag,
          isNot(head?.etag),
          reason: 'the weak form of the body',
        );
        // Ten bodies, one stat each. Ten sidecars read once each, the nine that
        // describe their bodies with no stat; the one that does not is read,
        // stated for its time, and read again to check the bytes: 2 reads.
        // 9 + 2 = 11 prefix reads, and 10 + 1 = 11 stats.
        expect(disk.calls['statFile'], 11);
        expect(disk.calls['readFilePrefix'], 11);
      });

      test('the first page lists the root, then one folder per level and one '
          'more to find out there is a next page', () async {
        await backend.listPage('', limit: 10);

        expect(disk.listings.map((listing) => listing.path), [
          '$_store/',
          '$_store/g00',
          '$_store/g00/s00',
          '$_store/g00/s01',
        ]);
      });

      test('a resumed page at the end lists only the folders on the path to its '
          'cursor and the ones it fills from', () async {
        // The page before the last ends at g09/s08/o9.
        final cursor = 'kg09/s08/o9';
        final page = await backend.listPage('', cursor: cursor, limit: 10);

        expect(page.entries.map((entry) => entry.key), keys.skip(990));
        expect(page.cursor, isNull);
        // The bound: the root, each folder on the path to the cursor (g09 and
        // g09/s08), and each folder entered after it to fill the page
        // (g09/s09). The 98 folders before the cursor are never listed.
        expect(disk.listings.map((listing) => listing.path), [
          '$_store/',
          '$_store/g09',
          '$_store/g09/s08',
          '$_store/g09/s09',
        ]);
        expect(disk.calls['statFile'], 10);
        // The page's one whole-file read is the clock, at its end (the table's
        // one per page); no sidecar is read.
        expect(disk.readPaths, everyElement(endsWith('/.cellar/clock')));
        expect(disk.readPaths, hasLength(1));
      });

      test(
        'a whole walk stats each object once and never lists recursively',
        () async {
          String? cursor;
          var seen = 0;
          var pages = 0;
          do {
            final page = await backend.listPage('', cursor: cursor, limit: 10);
            seen += page.entries.length;
            cursor = page.cursor;
            expect(
              ++pages,
              lessThanOrEqualTo(101),
              reason: 'the walk must end',
            );
          } while (cursor != null);

          expect(seen, 1000);
          expect(disk.listings.every((listing) => !listing.recursive), isTrue);
          expect(disk.calls['statFile'], 1000);
          // 1,000 objects in pages of 10 are 100 pages, and each page reads the
          // clock once at its end (the table's one per page). Nothing else is
          // read whole.
          expect(pages, 100);
          expect(disk.readPaths, everyElement(endsWith('/.cellar/clock')));
          expect(disk.readPaths, hasLength(100));
        },
      );
    });

    group('list', () {
      test(
        'reads the metadata of many objects at once, in bounded batches',
        () async {
          for (var i = 0; i < 200; i++) {
            await backend.write(
              'many/k$i',
              bytes('$i'),
              WriteOptions(contentType: 'text/plain', metadata: {'i': '$i'}),
            );
          }
          disk
            ..resetCounts()
            ..readTakesTurn = true;

          final infos = await backend.list('');

          expect(infos, hasLength(200));
          expect(
            {for (final info in infos) info.key: info.metadata['i']},
            {for (var i = 0; i < 200; i++) 'many/k$i': '$i'},
          );
          // 200 objects, each with a sidecar under 4,096 bytes: one prefix read
          // of each. The 200 fit one page of 256, which reads the clock once at
          // its end (the table's one per page); no sidecar is read whole.
          expect(disk.calls['readFilePrefix'], 200);
          expect(disk.readPaths, everyElement(endsWith('/.cellar/clock')));
          expect(disk.readPaths, hasLength(1));
          expect(disk.maxReadsInFlight, greaterThan(1));
          expect(disk.maxReadsInFlight, lessThanOrEqualTo(32));
          expect(disk.listings.every((listing) => !listing.recursive), isTrue);
        },
      );
    });
  });
}
