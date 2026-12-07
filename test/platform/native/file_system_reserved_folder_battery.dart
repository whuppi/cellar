/// The folder `.cellar` at the root of a filesystem bucket holds cellar's own
/// files, its lock files and its clock. No object lives there, and no walk,
/// listing, sweep or delete reaches it.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:cellar/cellar.dart';
import 'package:cellar/src/backends/file_system/file_system_backend_native.dart';
import 'package:test/test.dart';

import '../../harness/temp_dir.dart';
import '../../harness/volatile_file_system.dart';

Uint8List _bytes(int length) => Uint8List.fromList(List.filled(length, 3));

Future<List<String>> _filesUnder(
  VolatileFileSystem disk,
  String folder,
) async => [
  await for (final entry in disk.listFolder(folder, recursive: true))
    if (entry.isFile) entry.path,
];

void registerFileSystemReservedFolderTests() {
  group('over the volatile disk', () {
    late VolatileFileSystem disk;
    late FileSystemBackend backend;

    setUp(() {
      disk = VolatileFileSystem();
      backend = FileSystemBackend('/store', os: disk);
    });

    test(
      'a commit creates the folder, with the clock and a lock file',
      () async {
        await backend.write('a', _bytes(5));
        final files = await _filesUnder(disk, '/store/.cellar');
        expect(files, contains('/store/.cellar/clock'));
        expect(
          files.where((f) => f.startsWith('/store/.cellar/locks/')),
          isNotEmpty,
        );
      },
    );

    test('is in no listing and no page', () async {
      await backend.write('a', _bytes(5));
      await backend.write('d/b', _bytes(5));

      expect([for (final i in await backend.list('')) i.key], ['a', 'd/b']);
      final page = await backend.listPage('', limit: 100);
      expect([for (final e in page.entries) e.key], ['a', 'd/b']);
      expect(await backend.list('.'), isEmpty);
    });

    test('is left, with its files, by a delete of the empty prefix', () async {
      await backend.write('a', _bytes(5));
      await backend.write('d/b', _bytes(5));
      final before = await _filesUnder(disk, '/store/.cellar');

      await backend.deletePrefix('');

      expect(await backend.list(''), isEmpty);
      // The delete took every stripe, so every lock file is there now.
      final after = await _filesUnder(disk, '/store/.cellar');
      expect(after, containsAll(before));
      expect(after, hasLength(17));
      await backend.write('a', _bytes(5));
      expect(await backend.exists('a'), isTrue);
    });

    test('is left by the sweep of leftovers, whatever its age', () async {
      await backend.write('a', _bytes(5));
      final before = await _filesUnder(disk, '/store/.cellar');
      // The default clock of the fake dates every file to 1970.
      await backend.sweepTombstones();
      expect(await _filesUnder(disk, '/store/.cellar'), before);
    });

    test('is left by the removal of empty folders under a key', () async {
      await backend.write('x/y', _bytes(5));
      await backend.delete('x/y');
      await backend.write('x', _bytes(5));
      expect(await backend.exists('x'), isTrue);
      expect(await disk.fileExists('/store/.cellar/clock'), isTrue);
    });

    test('is not created by a delete, a prefix delete, a move or a metadata '
        'change of a bucket whose folder does not exist', () async {
      await backend.delete('a');
      await backend.deletePrefix('');
      await backend.deletePrefix('a/');
      await expectLater(
        backend.move('a', 'b'),
        throwsA(isA<ObjectNotFoundError>().having((e) => e.key, 'key', 'a')),
      );
      await expectLater(
        backend.replaceMetadata('a', contentType: 'type/x'),
        throwsA(isA<ObjectNotFoundError>().having((e) => e.key, 'key', 'a')),
      );
      expect(await disk.folderExists('/store'), isFalse);
      expect(await disk.folderExists('/store/.cellar'), isFalse);
      expect(disk.mutations, 0);
    });

    test('takes no object: a key that would lie in it is refused', () async {
      final cellar = Cellar.withBackends({
        'main': backend,
      }, defaultBucket: 'main');
      await cellar.open();
      for (final key in ['.cellar/clock', '.cellar/locks/0', '.cellar']) {
        await expectLater(
          cellar.write(key, _bytes(5)),
          throwsA(isA<InvalidKeyError>()),
          reason: key,
        );
      }
      await cellar.dispose();
    });
  });

  group('over a real folder', () {
    late Directory folder;
    late FileSystemBackend backend;

    setUp(() async {
      folder = await makeTempDir('cellar_reserved_');
      backend = FileSystemBackend(folder.path);
    });

    tearDown(() async {
      await folder.delete(recursive: true);
    });

    test(
      'holds the clock and the lock files, and no listing shows them',
      () async {
        await backend.write('a', _bytes(5));
        await backend.write('d/b', _bytes(5));

        expect(File('${folder.path}/.cellar/clock').lengthSync(), 16);
        expect(Directory('${folder.path}/.cellar/locks').existsSync(), isTrue);
        expect([for (final i in await backend.list('')) i.key], ['a', 'd/b']);

        final locks = {
          for (final e in Directory('${folder.path}/.cellar/locks').listSync())
            e.path,
        };
        await backend.deletePrefix('');
        expect(await backend.list(''), isEmpty);
        // The delete took every stripe, so every lock file is there now.
        final after = {
          for (final e in Directory('${folder.path}/.cellar/locks').listSync())
            e.path,
        };
        expect(after, containsAll(locks));
        expect(after, hasLength(16));
        expect(File('${folder.path}/.cellar/clock').existsSync(), isTrue);
      },
    );
  });
}
