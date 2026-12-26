/// The folder `.cellar` at the root of a filesystem bucket holds cellar's own
/// files, its lock files and its clock. No object lives there, and no walk,
/// listing, sweep or delete reaches it.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:cellar/cellar.dart';
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:cellar/src/testing/kit/list_all.dart';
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
      backend = fileSystemBackendWithSeams('/store', os: disk);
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
      // 16 lock files, the volume's lock file, under which the first write put
      // the format mark, the clock, the owner's file and the mark:
      // 16 + 1 + 1 + 1 + 1 = 20.
      expect(after, hasLength(20));
      await backend.write('a', _bytes(5));
      expect(await backend.exists('a'), isTrue);
    });

    test('is left by the sweep of leftovers, whatever its age', () async {
      await backend.write('a', _bytes(5));
      final before = await _filesUnder(disk, '/store/.cellar');
      // The default clock of the fake dates every file to 1970.
      await backend.capabilities.leftovers!.sweep();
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
        backend.capabilities.mover!.move('a', 'b'),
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
      for (final key in [
        '.cellar',
        '.cellar/clock',
        '.cellar/locks/0',
        '.cellar/format',
        '.cellar/volumes/db/a',
        '.cellar-state',
        'a/.cellar/b',
      ]) {
        await expectLater(
          cellar.write(key, _bytes(5)),
          throwsA(isA<InvalidKeyError>()),
          reason: key,
        );
      }
      await cellar.dispose();
    });

    test('S1: every cellar-owned thing lives inside it: clock, lock files, '
        'the format mark and the volumes', () async {
      await backend.write('a', _bytes(5));
      await backend.capabilities.volumes!.create('db/a');

      final files = await _filesUnder(disk, '/store');
      expect(files, contains('/store/.cellar/clock'));
      expect(files, contains('/store/.cellar/format'));
      expect(
        files.where((f) => f.startsWith('/store/.cellar/locks/')),
        isNotEmpty,
      );
      expect(await disk.folderExists('/store/.cellar/volumes/db/a'), isTrue);
      for (final path in files) {
        if (path == '/store/a' || path == '/store/a.meta.json') continue;
        expect(
          path.startsWith('/store/.cellar/'),
          isTrue,
          reason: '$path is outside the reserved folder',
        );
      }
    });

    test('S2/S4: an unknown file and folder inside it are skipped whole by '
        'list, page, an empty and a prefix delete, and the sweep, and stay '
        'byte for byte', () async {
      final stranger = Uint8List.fromList(List.generate(300, (i) => i % 251));
      await disk.createFolder('/store/.cellar');
      await disk.createFolder('/store/.cellar/stranger-folder');
      await disk.writeFile('/store/.cellar/stranger', stranger);
      await disk.writeFile('/store/.cellar/stranger-folder/child', stranger);
      await backend.write('a/x', _bytes(5));
      await backend.write('b', _bytes(5));
      await backend.capabilities.volumes!.create('db/a');

      expect([for (final i in await backend.list('')) i.key], ['a/x', 'b']);
      final page = await backend.listPage('', limit: 100);
      expect([for (final e in page.entries) e.key], ['a/x', 'b']);

      await backend.deletePrefix('a/');
      expect(await backend.capabilities.volumes!.keys(''), ['db/a']);
      await backend.deletePrefix('');
      await backend.capabilities.leftovers!.sweep();

      expect(await backend.capabilities.volumes!.keys(''), ['db/a']);
      expect(await disk.readFile('/store/.cellar/stranger'), stranger);
      expect(
        await disk.readFile('/store/.cellar/stranger-folder/child'),
        stranger,
      );
      expect(await backend.list(''), isEmpty);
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
      await backend.dispose();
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
        // The delete took every stripe, so every lock file is there now, and
        // the volume's, which the first write took for the format mark.
        final after = {
          for (final e in Directory('${folder.path}/.cellar/locks').listSync())
            e.path,
        };
        expect(after, containsAll(locks));
        expect(after, hasLength(17));
        expect(File('${folder.path}/.cellar/clock').existsSync(), isTrue);
      },
    );
  });
}
