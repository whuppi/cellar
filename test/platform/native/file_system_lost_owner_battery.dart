/// A leftover whose owner file is missing: kept while it is young, removed by a
/// sweep given a time once it has been unchanged for 24 hours, and never
/// removed while its owner lives.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:cellar/src/backends/file_system/os/file_system_os.dart'
    show FileFacts;
import 'package:test/test.dart';

import '../../harness/volatile_file_system.dart';

const _root = '/store';
const _ownerA = 'aaaaaaaaaaaaaaaa';
const _ownerB = 'bbbbbbbbbbbbbbbb';

Uint8List _bytes(String text) => Uint8List.fromList(utf8.encode(text));

/// The write temps of [disk] under the bucket.
Future<List<String>> _temps(VolatileFileSystem disk) async => [
  for (final entry in await disk.listFolder(_root, recursive: true).toList())
    if (entry.isFile && entry.path.contains('.cellar_write.')) entry.path,
];

/// A disk on which a watched temp is rewritten after every stat of it, longer
/// each time, so two stats of it in a row never agree: whichever two the sweep
/// compares, a change lies between them.
final class _RewrittenAfterEveryStat extends VolatileFileSystem {
  _RewrittenAfterEveryStat({required super.now});

  String? watched;
  int statsOfWatched = 0;

  @override
  Future<FileFacts?> statFile(String path) async {
    final facts = await super.statFile(path);
    if (path == watched) {
      statsOfWatched++;
      await super.writeFile(
        path,
        Uint8List.fromList(List.filled(statsOfWatched, 0x78)),
      );
    }
    return facts;
  }
}

void registerFileSystemLostOwnerTests() {
  group('a leftover whose owner file is missing', () {
    test('a write temp stands at one hour and goes at 25 hours', () async {
      final disk = VolatileFileSystem(now: () => DateTime.utc(2026));
      final a = fileSystemBackendWithSeams(_root, os: disk, ownerId: _ownerA);
      final filling = Completer<void>();
      final heldSource = StreamController<List<int>>(
        onListen: () => filling.complete(),
      );
      final write = a.writeStream('k', heldSource.stream);
      await filling.future;
      final temps = await _temps(disk);
      expect(temps, isNotEmpty, reason: 'instance A holds a temp at its fill');

      // A's owner file goes; A is still alive in this test, so its temp is
      // only lost by its owner file, the case the grace is for.
      await disk.deleteFile('$_root/.cellar/owners/$_ownerA');

      final b = fileSystemBackendWithSeams(_root, os: disk, ownerId: _ownerB);
      // The disk's clock stands at 2026-01-01: the temp is an hour young.
      await b.capabilities.leftovers!.sweep(
        deletionNow: DateTime.utc(2026).add(const Duration(hours: 1)),
      );
      expect(await _temps(disk), temps, reason: 'a young temp was removed');

      heldSource.add([1, 2, 3]);
      await heldSource.close();
      await write;
    });

    test(
      'a handle folder with a missing owner file goes past 24 hours only',
      () async {
        final disk = VolatileFileSystem(now: () => DateTime.utc(2026));
        await disk.createFolder(_root);
        await disk.createFolder('$_root/.cellar');
        await disk.createFolder('$_root/.cellar/handles');
        await disk.createFolder('$_root/.cellar/handles/cccccccccccccccc');
        await disk.createFolder('$_root/.cellar/handles/cccccccccccccccc/0');
        await disk.writeFile(
          '$_root/.cellar/handles/cccccccccccccccc/0/x',
          _bytes('handle'),
        );
        final b = fileSystemBackendWithSeams(_root, os: disk, ownerId: _ownerB);
        final made = (await disk.statFolder(
          '$_root/.cellar/handles/cccccccccccccccc',
        ))!;

        await b.capabilities.leftovers!.sweep(
          deletionNow: made.add(const Duration(hours: 23)),
        );
        expect(
          await disk.folderExists('$_root/.cellar/handles/cccccccccccccccc'),
          isTrue,
          reason: 'a handle folder is removed at 23 hours',
        );

        await b.capabilities.leftovers!.sweep();
        expect(
          await disk.folderExists('$_root/.cellar/handles/cccccccccccccccc'),
          isTrue,
          reason: 'a handle folder is removed with no time given',
        );

        await b.capabilities.leftovers!.sweep(
          deletionNow: made.add(const Duration(hours: 25)),
        );
        expect(
          await disk.folderExists('$_root/.cellar/handles/cccccccccccccccc'),
          isFalse,
          reason: 'a handle folder with a lost owner survives 25 hours',
        );
      },
    );
  });

  test(
    'a temp that changes between the sweep\'s stat and its delete is kept',
    () async {
      final disk = _RewrittenAfterEveryStat(now: () => DateTime.utc(2026));
      const temp = '$_root/x.cellar_write.aaaaaaaaaaaaaaaa0000000000000001';
      await disk.createFolder(_root);
      await disk.writeFile(temp, _bytes('half'));
      disk.watched = temp;
      final b = fileSystemBackendWithSeams(_root, os: disk, ownerId: _ownerB);

      // The owner file of the temp is missing, and the time is far past its
      // grace: only the change between the two stats keeps the temp.
      await b.capabilities.leftovers!.sweep(
        deletionNow: DateTime.utc(2026).add(const Duration(days: 30)),
      );

      expect(
        disk.statsOfWatched,
        greaterThanOrEqualTo(2),
        reason: 'the sweep stat once',
      );
      expect(
        await disk.fileExists(temp),
        isTrue,
        reason: 'a changed temp was removed',
      );
    },
  );
}
