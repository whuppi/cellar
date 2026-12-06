/// What a listing costs the disk, counted through the port: a page asks about
/// the entries it returns and nothing else, a resumed walk skips the folders
/// before its cursor, and `list` reads many objects' metadata at once.
library;

import 'dart:typed_data';

import 'package:cellar/src/backends/file_system/file_system_backend_native.dart';
import 'package:cellar/src/core/write_options.dart';
import 'package:test/test.dart';

import '../../harness/volatile_file_system.dart';

Uint8List bytes(String text) => Uint8List.fromList(text.codeUnits);

void registerFileSystemListPageTests() {
  group('listing cost on the filesystem', () {
    late VolatileFileSystem disk;
    late FileSystemBackend backend;
    setUp(() {
      disk = VolatileFileSystem();
      backend = FileSystemBackend('/store', os: disk);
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

      test('a page of 10 stats 10 files and reads no sidecar', () async {
        final page = await backend.listPage('', limit: 10);

        expect(page.entries.map((entry) => entry.key), keys.take(10));
        expect(disk.calls['statFile'], 10);
        expect(disk.calls['readFile'], isNull);
        expect(disk.calls['openRead'], isNull);
        expect(disk.calls['fileExists'], isNull);
        expect(page.cursor, isNotNull);
      });

      test('the first page lists the root, then one folder per level and one '
          'more to find out there is a next page', () async {
        await backend.listPage('', limit: 10);

        expect(disk.listings.map((listing) => listing.path), [
          '/store/',
          '/store/g00',
          '/store/g00/s00',
          '/store/g00/s01',
        ]);
      });

      test(
        'a resumed page at the end lists only the folders on the path to its '
        'cursor and the ones it fills from',
        () async {
          // The page before the last ends at g09/s08/o9.
          final cursor = 'kg09/s08/o9';
          final page = await backend.listPage('', cursor: cursor, limit: 10);

          expect(page.entries.map((entry) => entry.key), keys.skip(990));
          expect(page.cursor, isNull);
          // The bound: the root, each folder on the path to the cursor (g09 and
          // g09/s08), and each folder entered after it to fill the page
          // (g09/s09). The 98 folders before the cursor are never listed.
          expect(disk.listings.map((listing) => listing.path), [
            '/store/',
            '/store/g09',
            '/store/g09/s08',
            '/store/g09/s09',
          ]);
          expect(disk.calls['statFile'], 10);
          expect(disk.calls['readFile'], isNull);
        },
      );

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
          expect(disk.calls['readFile'], isNull);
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
            ..readLatency = Duration.zero;

          final infos = await backend.list('');

          expect(infos, hasLength(200));
          expect(
            {for (final info in infos) info.key: info.metadata['i']},
            {for (var i = 0; i < 200; i++) 'many/k$i': '$i'},
          );
          expect(disk.calls['readFile'], 200);
          expect(disk.maxReadsInFlight, greaterThan(1));
          expect(disk.maxReadsInFlight, lessThanOrEqualTo(32));
          expect(disk.listings.every((listing) => !listing.recursive), isTrue);
        },
      );
    });
  });
}
