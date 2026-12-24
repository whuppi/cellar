/// Holds the file system's key names through the backend: keys that differ only
/// in case are two objects, the keys the grammar refuses are objects of their
/// own inside the bucket, a prefix reaches the keys it names and no others, and
/// a stranger's file is neither listed nor deleted by the empty prefix.
///
/// Every case runs on a disk that keeps names exact and on one that folds case.
library;

import 'dart:typed_data';

import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/spec_checked_os.dart';
import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/contract/write_options.dart';
import 'package:cellar/src/format/record_check.dart' show FormatSpecViolation;
import 'package:cellar/src/testing/kit/list_all.dart';
import 'package:test/test.dart';

import '../../harness/volatile_file_system.dart';

/// The bucket of every case.
const _root = '/store';

/// A long key segment: over the limit at which the name is split.
final String _long = 'A' * 200;

Uint8List _bytes(String text) => Uint8List.fromList(text.codeUnits);

/// A disk that records every folder a listing reads.
class _CountingDisk extends VolatileFileSystem {
  _CountingDisk({required super.foldsCase});

  /// The folders listed, in order.
  final List<String> listed = [];

  @override
  Stream<FolderEntry> listFolder(String path, {required bool recursive}) {
    listed.add(path);
    return super.listFolder(path, recursive: recursive);
  }
}

/// Every path of [disk] under [folder], recursively, sorted.
Future<List<String>> _paths(VolatileFileSystem disk, String folder) async {
  final paths = [
    for (final entry in await disk.listFolder(folder, recursive: true).toList())
      entry.path,
  ]..sort();
  return paths;
}

/// The keys [backend] lists under [prefix], sorted.
Future<List<String>> _keys(FileSystemBackend backend, String prefix) async {
  final infos = await listAll(backend, prefix);
  return infos.map((info) => info.key).toList()..sort();
}

/// Every key a paged walk of [backend] under [prefix] yields, one per page,
/// resumed from each cursor.
Future<List<String>> _pagedKeys(
  FileSystemBackend backend,
  String prefix,
) async {
  final keys = <String>[];
  String? cursor;
  do {
    final page = await backend.listPage(prefix, cursor: cursor, limit: 1);
    keys.addAll(page.entries.map((entry) => entry.key));
    cursor = page.cursor;
  } while (cursor != null);
  return keys;
}

/// Registers the key-name tests, on an exact disk and on a folding one.
void registerKeyNamesTests() {
  test('the door takes a plain name away and never creates one', () async {
    final disk = VolatileFileSystem();
    await disk.createFolder('/store/Photos');
    for (final name in ['aA', 'bB', 'v1.', 'con', 'My File.txt', 'Photos/x']) {
      await disk.writeFile('/store/$name', _bytes(name));
    }
    final door = SpecCheckedFileSystemOs(disk, base: '/store');
    final refused = throwsA(isA<FormatSpecViolation>());
    for (final name in ['xX', 'v2.', 'nul.txt', 'a b', '.hidden', 'P/x']) {
      final path = '/store/$name';
      expect(() => door.writeFile(path, _bytes('x')), refused, reason: name);
      expect(() => door.createFolder(path), refused, reason: name);
      expect(() => door.renameOver('/store/aA', path), refused, reason: name);
    }
    await door.renameOver('/store/aA', '/store/a!a');
    await door.renameFolder('/store/Photos', '/store/!photos');
    for (final name in ['bB', 'v1.', 'con', 'My File.txt']) {
      await door.deleteFile('/store/$name');
    }
    await disk.createFolder('/store/.cellar');
    await disk.writeFile('/store/.cellar/Other', _bytes('x'));
    expect(() => door.deleteFile('/store/.cellar/Other'), refused);
    for (final record in ['.cellar-state', '.cellar-state-encrypted']) {
      for (final end in ['', '.meta.json']) {
        await door.writeFile('/store/$record$end', _bytes('x'));
      }
    }
    // A write temp and a tombstone are named by their marker and the owner's
    // hex alone, and a name with the file's name in front is never created.
    const hex = '0123456789abcdef';
    await door.writeFile('/store/.cellar_write.$hex$hex', _bytes('x'));
    await door.writeFile('/store/.cellar_tombstone.$hex', _bytes('x'));
    expect(
      () => door.writeFile(
        '/store/.cellar-state.meta.json.cellar_write.$hex$hex',
        _bytes('x'),
      ),
      refused,
    );
    expect(
      () => door.writeFile(
        '/store/.cellar-state.meta.json.cellar_tombstone.$hex',
        _bytes('x'),
      ),
      refused,
    );
  });

  for (final folds in [false, true]) {
    group('key names on a ${folds ? 'folding' : 'case-exact'} disk', () {
      late VolatileFileSystem disk;
      late FileSystemBackend backend;

      setUp(() {
        disk = VolatileFileSystem(foldsCase: folds);
        backend = fileSystemBackendWithSeams(_root, os: disk);
      });

      tearDown(() => backend.dispose());

      test('aA and aa are two objects: write, read, head, delete one, copy, '
          'metadata, list', () async {
        await backend.write('aA', _bytes('upper'));
        await backend.write('aa', _bytes('lower'));
        expect(await backend.read('aA'), _bytes('upper'));
        expect(await backend.read('aa'), _bytes('lower'));
        expect((await backend.head('aA'))?.key, 'aA');
        await backend.delete('aA');
        expect(await backend.exists('aA'), isFalse);
        expect(await backend.read('aa'), _bytes('lower'));
        await backend.copy('aa', 'aB');
        expect(await backend.read('aB'), _bytes('lower'));
        await backend.replaceMetadata('aa', contentType: 'text/plain');
        expect((await backend.head('aa'))?.contentType, 'text/plain');
        expect(await _keys(backend, ''), ['aB', 'aa']..sort());
      });

      test('Photos/x beside photos/y are two keys', () async {
        await backend.write('Photos/x', _bytes('x'));
        await backend.write('photos/y', _bytes('y'));
        expect(await backend.read('Photos/x'), _bytes('x'));
        expect(await backend.read('photos/y'), _bytes('y'));
        expect(await _keys(backend, ''), ['Photos/x', 'photos/y']);
      });

      test('x beside x.META.JSON are two keys, and the sidecar of x is not '
          'x.META.JSON', () async {
        await backend.write(
          'x',
          _bytes('body'),
          const WriteOptions(metadata: {'a': 'b'}),
        );
        await backend.write('x.META.JSON', _bytes('other'));
        expect((await backend.head('x'))?.metadata, {'a': 'b'});
        expect(await backend.read('x.META.JSON'), _bytes('other'));
        expect(await _keys(backend, ''), ['x', 'x.META.JSON']);
      });

      test('aux.txt, nul, con/x and v1. are objects of their own', () async {
        const keys = ['aux.txt', 'nul', 'con/x', 'v1.'];
        for (final key in keys) {
          await backend.write(key, _bytes(key));
        }
        for (final key in keys) {
          expect(await backend.read(key), _bytes(key));
        }
        expect(await _keys(backend, ''), ([...keys]..sort()));
      });

      test('every prefix of con, contact and Con/x reaches the keys it starts '
          'with, as a raw prefix', () async {
        const keys = ['con', 'contact', 'Con/x', 'con2/z'];
        for (final key in keys) {
          await backend.write(key, _bytes(key));
        }
        for (final prefix in [
          'c',
          'co',
          'con',
          'con/',
          'con2',
          'Con',
          'Con/',
          'contact',
          'conta',
          'x',
        ]) {
          expect(
            await _keys(backend, prefix),
            keys.where((key) => key.startsWith(prefix)).toList()..sort(),
            reason: 'the prefix "$prefix"',
          );
        }
      });

      test('a paged walk with limit 1 yields every key once, with a cursor on '
          'each page', () async {
        const keys = [
          'aA',
          'aa',
          'Photos/x',
          'photos/y',
          'x',
          'x.META.JSON',
          'aux.txt',
          'nul',
          'con/x',
          'v1.',
          'conz',
          'contact',
        ];
        final split = '${_long}x';
        for (final key in [...keys, split, _long]) {
          await backend.write(key, _bytes(key));
        }
        final paged = await _pagedKeys(backend, '');
        expect(paged.toSet().length, paged.length);
        expect(paged.toSet(), {...keys, split, _long});
      });

      test('a split name is an object, and a key under it conflicts as a short '
          'one does', () async {
        await backend.write('a', _bytes('a'));
        await expectLater(
          backend.write('a/b', _bytes('b')),
          throwsA(isA<KeyConflictError>()),
        );
        await backend.write(_long, _bytes('long'));
        await expectLater(
          backend.write('$_long/b', _bytes('b')),
          throwsA(isA<KeyConflictError>()),
        );
        expect(await backend.read(_long), _bytes('long'));
      });

      test('a split name as a folder holds keys under it, and its object '
          'conflicts as a short one does', () async {
        await backend.write('$_long/b', _bytes('b'));
        expect(await backend.read('$_long/b'), _bytes('b'));
        await expectLater(
          backend.write(_long, _bytes('long')),
          throwsA(isA<KeyConflictError>()),
        );
      });

      test('the keys the grammar refuses are objects of their own, inside the '
          'bucket and never in .cellar', () async {
        await backend.write('warm', _bytes('warm'));
        final before = await _paths(disk, _root);
        final refused = [
          'My File.txt',
          '.hidden',
          '../x',
          'a//b',
          '/x',
          'a:b',
          '\u{1F600}',
          '\u00e9',
          'e\u0301',
        ];
        for (final key in refused) {
          await backend.write(key, _bytes(key));
        }
        for (final key in refused) {
          expect(await backend.read(key), _bytes(key), reason: key);
        }
        final listed = await _keys(backend, '');
        expect(listed.toSet(), {'warm', ...refused});
        final after = await _paths(disk, '/');
        expect(
          after.where((path) => path != _root && !path.startsWith('$_root/')),
          isEmpty,
          reason: 'a path outside the bucket',
        );
        final added = after.where((path) => !before.contains(path));
        // The stripe locks are the backend's own names, one per stripe; a key
        // adds nothing else under .cellar.
        final stripeLock = RegExp(
          '^${RegExp.escape(_root)}/\\.cellar/locks/[0-9a-f]+\$',
        );
        expect(
          added.where(
            (path) =>
                path.startsWith('$_root/.cellar') && !stripeLock.hasMatch(path),
          ),
          isEmpty,
          reason: 'a path inside .cellar that is no stripe lock',
        );
      });

      test('a walk never enters a folder that names no key', () async {
        final counting = _CountingDisk(foldsCase: folds);
        final walker = fileSystemBackendWithSeams(_root, os: counting);
        addTearDown(walker.dispose);
        await walker.write('kept', _bytes('kept'));
        await counting.createFolder('$_root/.git');
        for (var i = 0; i < 5; i++) {
          await counting.writeFile('$_root/.git/f$i', _bytes('git'));
        }
        await counting.createFolder('$_root/Foo');
        await counting.writeFile('$_root/Foo/bar', _bytes('foo'));
        counting.listed.clear();
        expect(await _keys(walker, ''), ['kept']);
        expect(
          counting.listed.where((path) => path.contains('/.git')),
          isEmpty,
        );
        expect(counting.listed.where((path) => path.contains('/Foo')), isEmpty);
      });

      test(
        'a stranger file is neither listed nor deleted by the empty prefix',
        () async {
          await backend.write('kept', _bytes('kept'));
          await disk.writeFile('$_root/!AA', _bytes('stranger'));
          await disk.writeFile('$_root/.DS_Store', _bytes('stranger'));
          expect(await _keys(backend, ''), ['kept']);
          await backend.deletePrefix('');
          expect(await backend.exists('kept'), isFalse);
          expect(await disk.fileExists('$_root/!AA'), isTrue);
          expect(await disk.fileExists('$_root/.DS_Store'), isTrue);
        },
      );

      test(
        'deletePrefix v removes v1. with its sidecar, and keeps w',
        () async {
          await backend.write(
            'v1.',
            _bytes('v1'),
            const WriteOptions(metadata: {'a': 'b'}),
          );
          await backend.write('v2', _bytes('v2'));
          await backend.write('w', _bytes('w'));
          await backend.deletePrefix('v');
          expect(await _keys(backend, ''), ['w']);
          final left = await _paths(disk, _root);
          expect(left.where((path) => path.contains('v1')), isEmpty);
        },
      );

      test('deletePrefix v1 removes v1. and keeps v2', () async {
        await backend.write('v1.', _bytes('v1'));
        await backend.write('v2', _bytes('v2'));
        await backend.deletePrefix('v1');
        expect(await _keys(backend, ''), ['v2']);
      });

      test('deletePrefix con removes con, contact, conx and con/y, and keeps '
          'Con/x', () async {
        for (final key in ['con', 'contact', 'conx', 'con2/y', 'Con/x']) {
          await backend.write(key, _bytes(key));
        }
        await backend.deletePrefix('con');
        expect(await _keys(backend, ''), ['Con/x']);
      });

      test('deletePrefix Con removes Con/x only', () async {
        for (final key in ['con', 'Con/x', 'Con/y']) {
          await backend.write(key, _bytes(key));
        }
        await backend.deletePrefix('Con');
        expect(await _keys(backend, ''), ['con']);
      });

      test('deletePrefix x.m keeps x and its metadata', () async {
        await backend.write(
          'x',
          _bytes('body'),
          const WriteOptions(metadata: {'a': 'b'}),
        );
        await backend.deletePrefix('x.m');
        expect(await backend.read('x'), _bytes('body'));
        expect((await backend.head('x'))?.metadata, {'a': 'b'});
      });

      test('a prefix that reaches one of two keys in one split-piece folder '
          'removes that key only', () async {
        await backend.write('${_long}a', _bytes('a'));
        await backend.write('${_long}b', _bytes('b'));
        await backend.deletePrefix('${_long}a');
        expect(await _keys(backend, ''), ['${_long}b']);
      });
    });
  }
}
