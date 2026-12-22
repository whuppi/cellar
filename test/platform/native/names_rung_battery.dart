/// Holds the names rung: a store an earlier build wrote, with its names plain,
/// opens with every key readable and the list exact, a second open renames
/// nothing, and a store with nothing plain changes no byte on open.
///
/// Every case runs on a disk that folds case and on one that keeps names exact.
/// The cases only an exact disk can hold (`aa` beside `aA`, the escaped `a!a`
/// beside the plain `aA`) run on the exact one.
library;

import 'dart:convert';
import 'dart:io' show File, FileSystemException;
import 'dart:typed_data';

import 'package:cellar/src/backends/file_system/file_system_backend_native.dart';
import 'package:cellar/src/backends/file_system/format/file_system_format.dart'
    show fileSystemFormatVersion, formatMarkName, writeFileSystemFormatMark;
import 'package:cellar/src/backends/file_system/os/spec_checked_os.dart'
    show SpecCheckedFileSystemOs;
import 'package:cellar/src/format/record_check.dart' show Carried;
import 'package:cellar/src/backends/file_system/format/file_system_names_rung.dart';
import 'package:cellar/src/core/write_options.dart';
import 'package:cellar/src/core/durability.dart';
import 'package:cellar/src/testing/list_all.dart';
import 'package:test/test.dart';

import '../../harness/temp_dir.dart';
import '../../harness/volatile_file_system.dart';

/// The bucket of every case.
const _root = '/store';

/// A name of 200 capitals: over the limit an escaped name may take whole.
final String _long = 'A' * 200;

/// A folder of 200 capitals, holding one object.
final String _longFolder = 'B' * 200;

/// A write temp name as a 1.0.0 build wrote one: a body, a marker, 32 hex digits.
const String _tempName = 'Tmp.cellar_write.0123456789abcdef0123456789abcdef';

Uint8List _bytes(String text) => Uint8List.fromList(utf8.encode(text));

/// A sidecar as the 1.0.0 build wrote one: no mark, only the content type and
/// the metadata.
Uint8List _sidecar(Map<String, String> metadata) =>
    _bytes(jsonEncode({'contentType': 'text/plain', 'metadata': metadata}));

/// One object of the old store: its key, the path the old build wrote its body
/// at, its bytes and its metadata.
typedef _Old = ({
  String key,
  String path,
  String body,
  Map<String, String> metadata,
});

/// Writes a 1.0.0 store onto [disk]: the names an old build wrote, plain, with
/// their sidecars; a stranger, a write temp and an orphan sidecar. An exact disk
/// also holds `aa` beside `aA`, and the escaped `a!a` an old build left beside
/// the plain `aA` after an interrupted run.
Future<List<_Old>> _writeOldStore(VolatileFileSystem disk) async {
  await disk.createFolder(_root);
  await disk.createFolder('$_root/Photos');
  await disk.createFolder('$_root/$_longFolder');
  await disk.createFolder('$_root/$_longFolder/Inner');
  final objects = <_Old>[
    (key: 'aA', path: '$_root/aA', body: 'upper', metadata: {'a': '1'}),
    (
      key: 'Photos/IMG_1.JPG',
      path: '$_root/Photos/IMG_1.JPG',
      body: 'photo',
      metadata: {'k': 'v'},
    ),
    (key: 'v1.', path: '$_root/v1.', body: 'v1', metadata: {}),
    (key: 'con', path: '$_root/con', body: 'con', metadata: {}),
    (key: _long, path: '$_root/$_long', body: 'long', metadata: {}),
    (
      key: '$_longFolder/x',
      path: '$_root/$_longFolder/x',
      body: 'child',
      metadata: {},
    ),
    (
      key: '$_longFolder/Inner/IMG_2.JPG',
      path: '$_root/$_longFolder/Inner/IMG_2.JPG',
      body: 'deep',
      metadata: {'d': '1'},
    ),
    (
      key: 'My File.txt',
      path: '$_root/My File.txt',
      body: 'file',
      metadata: {'m': 'n'},
    ),
    (
      key: '!notes!.txt',
      path: '$_root/!notes!.txt',
      body: 'notes',
      metadata: {},
    ),
    (key: '!!x', path: '$_root/!!x', body: 'x', metadata: {}),
    if (!disk.foldsCase)
      (key: 'aa', path: '$_root/aa', body: 'lower', metadata: {}),
  ];
  for (final object in objects) {
    await disk.writeFile(object.path, _bytes(object.body));
    if (object.metadata.isNotEmpty) {
      await disk.writeFile(
        '${object.path}.meta.json',
        _sidecar(object.metadata),
      );
    }
  }
  if (!disk.foldsCase) {
    // The escaped twin an old build left beside the plain `aA`.
    await disk.writeFile('$_root/a!a', _bytes('escaped'));
  }
  await disk.writeFile('$_root/.DS_Store', _bytes('stranger'));
  await disk.writeFile('$_root/$_tempName', _bytes('partial'));
  await disk.writeFile('$_root/Orphan.meta.json', _sidecar({'o': 'p'}));
  return objects;
}

/// Every path of [disk] under [folder], recursively, sorted.
Future<List<String>> _paths(VolatileFileSystem disk, String folder) async {
  final paths = [
    for (final entry in await disk.listFolder(folder, recursive: true).toList())
      entry.path,
  ]..sort();
  return paths;
}

/// The bytes of every file of [disk] under [folder], by path.
Future<Map<String, Uint8List>> _contents(
  VolatileFileSystem disk,
  String folder,
) async {
  final contents = <String, Uint8List>{};
  for (final path in await _paths(disk, folder)) {
    if (await disk.fileExists(path)) contents[path] = await disk.readFile(path);
  }
  return contents;
}

/// Writes an interrupted store onto [disk], as an old build leaves it after a run
/// that died between two renames. `aA` is plain with its sidecar, and its
/// escaped twin `a!a` still holds the older object with its sidecar. `Bb` is
/// plain with no sidecar, and `b!b` holds an older object that has one.
Future<List<_Old>> _writeInterrupted(VolatileFileSystem disk) async {
  await disk.createFolder(_root);
  await disk.writeFile('$_root/a!a', _bytes('escaped'));
  await disk.writeFile('$_root/a!a.meta.json', _sidecar({'old': '1'}));
  await disk.writeFile('$_root/aA', _bytes('upper'));
  await disk.writeFile('$_root/aA.meta.json', _sidecar({'a': '1'}));
  await disk.writeFile('$_root/Bb', _bytes('plain'));
  await disk.writeFile('$_root/b!b', _bytes('older'));
  await disk.writeFile('$_root/b!b.meta.json', _sidecar({'old': '1'}));
  return [
    (key: 'aA', path: '$_root/aA', body: 'upper', metadata: {'a': '1'}),
    (key: 'Bb', path: '$_root/Bb', body: 'plain', metadata: {}),
    (key: 'bB', path: '$_root/b!b', body: 'older', metadata: {'old': '1'}),
  ];
}

/// Writes a store onto [disk] whose folder `Photos` an old build made again
/// beside `!photos`, after an interrupted run: the plain folder holds the newer
/// objects, a folder both have, one only it has, and a stranger's file.
Future<List<_Old>> _writeMerged(VolatileFileSystem disk) async {
  const old = '$_root/!photos';
  const again = '$_root/Photos';
  for (final folder in ['$old/both', '$again/both', '$again/Sub']) {
    await disk.createFolder(folder);
  }
  Future<void> put(String path, String body, Map<String, String> metadata) =>
      _put(disk, path, body, metadata);
  await put('$old/x', 'older', {'old': '1'});
  await put('$old/!i!m!g_1.!j!p!g', 'older', {'old': '1'});
  await put('$old/kept', 'kept', {'k': '1'});
  await put('$old/both/z', 'z', {'z': '1'});
  await put('$again/x', 'newer', {});
  await put('$again/IMG_1.JPG', 'newer', {'n': '1'});
  await put('$again/both/w', 'w', {'w': '1'});
  await put('$again/Sub/Y', 'y', {'y': '1'});
  await disk.writeFile('$again/.DS_Store', _bytes('stranger'));
  _Old one(String key, String path, String body, Map<String, String> meta) =>
      (key: key, path: path, body: body, metadata: meta);
  return [
    one('Photos/x', '$again/x', 'newer', {}),
    one('Photos/IMG_1.JPG', '$again/IMG_1.JPG', 'newer', {'n': '1'}),
    one('Photos/kept', '$old/kept', 'kept', {'k': '1'}),
    one('Photos/both/z', '$old/both/z', 'z', {'z': '1'}),
    one('Photos/both/w', '$again/both/w', 'w', {'w': '1'}),
    one('Photos/Sub/Y', '$again/Sub/Y', 'y', {'y': '1'}),
  ];
}

/// Writes [body] at [path], and its sidecar when it has [metadata].
Future<void> _put(
  VolatileFileSystem disk,
  String path,
  String body,
  Map<String, String> metadata,
) async {
  await disk.writeFile(path, _bytes(body));
  if (metadata.isEmpty) return;
  await disk.writeFile('$path.meta.json', _sidecar(metadata));
}

/// Every cut of the rung's first open of the store [arrange] writes, on a disk
/// that folds case or not: a kill at each mutation, and a power cut over the
/// crash states of every kill and of the completed open. Each state must read
/// every key with its bytes, metadata and lastModified, list exactly the keys,
/// and hold no plain name once the mark is on it.
Future<void> _everyCut({
  required bool folds,
  required Future<List<_Old>> Function(VolatileFileSystem disk) arrange,
}) async {
  final probe = VolatileFileSystem(foldsCase: folds);
  final old = await arrange(probe);
  final modified = {
    for (final object in old)
      object.key: (await probe.statFile(object.path))!.modified,
  };
  probe.settle();
  final before = probe.mutations;
  await listAll(fileSystemBackendWithSeams(_root, os: probe), '');
  final points = probe.mutations - before;
  expect(points, greaterThan(0), reason: 'the open made no mutation');
  for (final state in probe.oneOffStates()) {
    await _checkCut(
      state,
      old,
      modified,
      'a power cut after the open returned',
    );
  }
  for (var kill = 1; kill <= points; kill++) {
    final disk = VolatileFileSystem(foldsCase: folds);
    await arrange(disk);
    disk.settle();
    disk.failAt(kill);
    await expectLater(
      listAll(fileSystemBackendWithSeams(_root, os: disk), ''),
      throwsA(isA<SimulatedCrash>()),
      reason: 'the open survived a kill at mutation $kill of $points',
    );
    for (final state in disk.oneOffStates()) {
      await _checkCut(state, old, modified, 'a power cut at mutation $kill');
    }
  }
}

/// Checks one state of a cut: a mark on it means no plain name is left, and a
/// new open reads every key and lists them exactly, with no plain name left.
Future<void> _checkCut(
  VolatileFileSystem state,
  List<_Old> old,
  Map<String, DateTime> modified,
  String at,
) async {
  if (await state.fileExists('$_root/.cellar/$formatMarkName')) {
    expect(
      await _plainNames(state),
      0,
      reason: 'the mark is on a disk with a plain name, $at',
    );
  }
  final fresh = fileSystemBackendWithSeams(_root, os: state);
  addTearDown(fresh.dispose);
  for (final object in old) {
    expect(
      await fresh.read(object.key),
      _bytes(object.body),
      reason: 'the bytes of ${object.key}, $at',
    );
    final info = await fresh.head(object.key);
    expect(info?.metadata, object.metadata, reason: '${object.key}, $at');
    expect(
      info?.lastModified,
      modified[object.key],
      reason: 'lastModified of ${object.key}, $at',
    );
  }
  expect(
    [for (final info in await listAll(fresh, '')) info.key]..sort(),
    [for (final object in old) object.key]..sort(),
    reason: 'the list, $at',
  );
  expect(await _plainNames(state), 0, reason: 'a plain name after open, $at');
}

/// The rung's own writes, in its order: renames, the flush of what they changed,
/// then the mark. The open's later steps flush the disk too, which hides an
/// unflushed rename from a cut of the open, so the rung is cut on its own.
Future<void> _rungAct(VolatileFileSystem disk) async {
  final rung = FileSystemNamesRung(
    os: SpecCheckedFileSystemOs(disk, base: _root),
    folder: _root,
    durability: Durability.relaxed,
  );
  await rung.renameAll();

  await disk.createFolder('$_root/.cellar');
  await writeFileSystemFormatMark(
    SpecCheckedFileSystemOs(disk, base: _root),
    '$_root/.cellar',
    version: fileSystemFormatVersion,
    born: 1,
    tempName: '0123456789abcdef0123456789abcdef',
    minor: 1,
    durability: Durability.relaxed,
    carried: Carried.none,
  );
}

/// Every cut of [_rungAct] on the store [arrange] writes: a kill at each of its
/// mutations, and a power cut over every state of each cut and of the completed
/// act. A state with the mark on it holds no plain name.
Future<void> _rungCut({
  required bool folds,
  required Future<List<_Old>> Function(VolatileFileSystem disk) arrange,
}) async {
  final probe = VolatileFileSystem(foldsCase: folds);
  await arrange(probe);
  probe.settle();
  final before = probe.mutations;
  await _rungAct(probe);
  final points = probe.mutations - before;
  expect(points, greaterThan(0), reason: 'the rung made no mutation');
  for (final state in probe.crashStates()) {
    await _checkMark(state, 'after the rung');
  }
  for (var kill = 1; kill <= points; kill++) {
    final disk = VolatileFileSystem(foldsCase: folds);
    await arrange(disk);
    disk.settle();
    disk.failAt(kill);
    await expectLater(
      _rungAct(disk),
      throwsA(isA<SimulatedCrash>()),
      reason: 'the rung survived a kill at mutation $kill of $points',
    );
    for (final state in disk.crashStates()) {
      await _checkMark(state, 'a kill at mutation $kill of the rung');
    }
  }
}

/// A state with the mark on it holds no plain name.
Future<void> _checkMark(VolatileFileSystem state, String at) async {
  if (await state.fileExists('$_root/.cellar/$formatMarkName')) {
    expect(
      await _plainNames(state),
      0,
      reason: 'the mark is on a disk with a plain name, $at',
    );
  }
}

/// How many names of [disk] under the bucket are plain.
Future<int> _plainNames(VolatileFileSystem disk) => FileSystemNamesRung(
  os: SpecCheckedFileSystemOs(disk, base: _root),
  folder: _root,
  durability: Durability.relaxed,
).countPlain();

/// The rung over a real folder of this machine's temp area, whatever that
/// volume does with letter case.
void _registerRealFolder() {
  test('the names rung over a real folder', () async {
    final temp = await makeTempDir('names_rung_');
    addTearDown(() => temp.delete(recursive: true));
    final root = '${temp.path}/store';
    const metadata = {'k': 'v'};
    final keys = ['aA', 'Photos/IMG_1.JPG', 'v1.', _long, '$_longFolder/In/Y'];
    for (final key in keys) {
      final file = File('$root/$key');
      await file.parent.create(recursive: true);
      await file.writeAsBytes(_bytes(key));
      await File('${file.path}.meta.json').writeAsBytes(_sidecar(metadata));
    }
    final modified = {
      for (final key in keys) key: File('$root/$key').lastModifiedSync(),
    };
    for (var open = 1; open <= 2; open++) {
      final backend = fileSystemBackendWithSeams(root);
      expect(
        [for (final info in await listAll(backend, '')) info.key]..sort(),
        [...keys]..sort(),
      );
      for (final key in keys) {
        expect(await backend.read(key), _bytes(key), reason: key);
        final info = await backend.head(key);
        expect(info?.metadata, metadata, reason: key);
        expect(
          info?.lastModified.isAtSameMomentAs(modified[key]!),
          isTrue,
          reason: 'lastModified of $key, open $open',
        );
      }
      if (open == 2) {
        await backend.write('aa', _bytes('lower'));
        expect(await backend.read('aA'), _bytes('aA'));
        expect(await backend.read('aa'), _bytes('lower'));
      }
      await backend.dispose();
    }
  });
}

/// Registers the names rung tests, on a folding disk and on an exact one.
void registerNamesRungTests() {
  _registerRealFolder();
  for (final folds in [true, false]) {
    group(
      'every cut of the names rung on a ${folds ? 'folding' : 'case-exact'} disk',
      () {
        test('a 1.0.0 store: a kill at each mutation of the first open, and a power '
            'cut over every state', () async {
          await _everyCut(folds: folds, arrange: _writeOldStore);
        });

        test(
          'the rung on a 1.0.0 store: a kill at each of its mutations, and a '
          'power cut over every state',
          () async {
            await _rungCut(folds: folds, arrange: _writeOldStore);
          },
        );

        test(
          'the rung on an interrupted store: a kill at each of its mutations, '
          'and a power cut over every state',
          () async {
            await _rungCut(folds: folds, arrange: _writeInterrupted);
          },
        );

        test('an interrupted store: a kill at each mutation of the first open, '
            'and a power cut over every state', () async {
          await _everyCut(folds: folds, arrange: _writeInterrupted);
        });

        test('a folder made again beside its new name: a kill at each mutation '
            'of the first open, and a power cut over every state', () async {
          await _everyCut(folds: folds, arrange: _writeMerged);
        });
      },
    );
  }
  for (final folds in [true, false]) {
    group('the names rung on a ${folds ? 'folding' : 'case-exact'} disk', () {
      late VolatileFileSystem disk;

      setUp(() {
        disk = VolatileFileSystem(foldsCase: folds);
      });

      test('a 1.0.0 store opens: every key reads its bytes, metadata and '
          'lastModified', () async {
        final old = await _writeOldStore(disk);
        final modified = {
          for (final object in old)
            object.key: (await disk.statFile(object.path))!.modified,
        };
        final backend = fileSystemBackendWithSeams(_root, os: disk);
        addTearDown(backend.dispose);
        for (final object in old) {
          expect(
            await backend.read(object.key),
            _bytes(object.body),
            reason: 'the bytes of ${object.key}',
          );
          final info = await backend.head(object.key);
          expect(info?.metadata, object.metadata, reason: object.key);
          expect(
            info?.lastModified,
            modified[object.key],
            reason: 'lastModified of ${object.key}',
          );
        }
      });

      test('the list of a 1.0.0 store is exact', () async {
        final old = await _writeOldStore(disk);
        final backend = fileSystemBackendWithSeams(_root, os: disk);
        addTearDown(backend.dispose);
        final listed = [for (final info in await listAll(backend, '')) info.key]
          ..sort();
        expect(listed, [for (final object in old) object.key]..sort());
      });

      test('a stranger and a write temp are left, and an orphan sidecar is '
          'neither a key nor kept under its plain name', () async {
        await _writeOldStore(disk);
        final backend = fileSystemBackendWithSeams(_root, os: disk);
        addTearDown(backend.dispose);
        expect(await backend.exists('Orphan'), isFalse);
        expect(await disk.fileExists('$_root/Orphan.meta.json'), isFalse);
        expect(await disk.fileExists('$_root/.DS_Store'), isTrue);
        expect(await disk.readFile('$_root/.DS_Store'), _bytes('stranger'));
      });

      test(
        'a takeover that fails leaves the names renamed and no mark, and the '
        'next open takes over and marks',
        () async {
          final old = await _writeOldStore(disk);
          const mark = '$_root/.cellar/$formatMarkName';
          disk.backupTakeOverFailure = const FileSystemException(
            'injected',
            _root,
          );
          final first = fileSystemBackendWithSeams(_root, os: disk);
          for (final object in old) {
            expect(await first.read(object.key), _bytes(object.body));
          }
          await first.dispose();
          expect(await _plainNames(disk), 0);
          expect(await disk.fileExists(mark), isFalse);
          disk.backupTakeOverFailure = null;
          final second = fileSystemBackendWithSeams(_root, os: disk);
          addTearDown(second.dispose);
          await second.write('new', _bytes('new'));
          expect(await disk.fileExists(mark), isTrue);
          for (final object in old) {
            expect(await second.read(object.key), _bytes(object.body));
          }
        },
      );

      test('an older build used again after the upgrade: the next open finds '
          'what it wrote', () async {
        final first = fileSystemBackendWithSeams(_root, os: disk);
        const options = WriteOptions(metadata: {'by': 'new'});
        for (final key in ['aA', 'Photos/IMG_1.JPG', 'low']) {
          await first.write(key, _bytes('new'), options);
        }
        await first.dispose();
        // The older build does not find `aA`, writes it again, and adds more.
        await disk.createFolder('$_root/Photos/Sub');
        await _put(disk, '$_root/aA', 'old build', {'by': 'old'});
        await _put(disk, '$_root/Photos/New.txt', 'added', {});
        await _put(disk, '$_root/Photos/Sub/x', 'deep', {'d': '1'});
        final second = fileSystemBackendWithSeams(_root, os: disk);
        addTearDown(second.dispose);
        final want = {
          'aA': ('old build', {'by': 'old'}),
          'Photos/IMG_1.JPG': ('new', {'by': 'new'}),
          'low': ('new', {'by': 'new'}),
          'Photos/New.txt': ('added', <String, String>{}),
          'Photos/Sub/x': ('deep', {'d': '1'}),
        };
        expect(
          [for (final info in await listAll(second, '')) info.key]..sort(),
          want.keys.toList()..sort(),
        );
        for (final MapEntry(:key, value: (body, metadata)) in want.entries) {
          expect(await second.read(key), _bytes(body), reason: key);
          expect((await second.head(key))?.metadata, metadata, reason: key);
        }
      });

      test('two instances that open an old store at once: one renames, the '
          'other waits, and both read every key', () async {
        final old = await _writeOldStore(disk);
        final notices = <String>[];
        final both = [
          for (var i = 0; i < 2; i++)
            fileSystemBackendWithSeams(_root, os: disk, onNotice: notices.add),
        ];
        for (final backend in both) {
          addTearDown(backend.dispose);
        }
        final lists = await Future.wait([
          for (final backend in both) listAll(backend, ''),
        ]);
        for (final list in lists) {
          expect(
            [for (final info in list) info.key]..sort(),
            [for (final object in old) object.key]..sort(),
          );
        }
        for (final backend in both) {
          for (final object in old) {
            expect(await backend.read(object.key), _bytes(object.body));
          }
        }
        expect(notices.where((n) => n.contains('renaming')), hasLength(1));
      });

      test('the notices: the count before the first rename, one at each step, '
          'and the end', () async {
        await disk.createFolder(_root);
        for (var i = 0; i < 7; i++) {
          await disk.writeFile('$_root/A$i', _bytes('x'));
        }
        final notices = <String>[];
        final rung = FileSystemNamesRung(
          os: SpecCheckedFileSystemOs(disk, base: _root),
          folder: _root,
          durability: Durability.relaxed,
          onNotice: notices.add,
          noticeEvery: 3,
        );
        expect(await rung.renameAll(), 7);
        expect(notices, [
          'cellar: renaming 7 names an earlier build wrote plain',
          'cellar: renamed 3 of 7 names',
          'cellar: renamed 6 of 7 names',
          'cellar: renamed 7 names',
        ]);
        expect(await rung.renameAll(), 0);
        expect(notices, hasLength(4));
      });

      test('a merged folder that holds a stranger stays, with nothing else in '
          'it, and no later open counts it', () async {
        await _writeMerged(disk);
        final notices = <String>[];
        final first = fileSystemBackendWithSeams(
          _root,
          os: disk,
          onNotice: notices.add,
        );
        await listAll(first, '');
        await first.dispose();
        expect(notices, isNotEmpty);
        expect(await _paths(disk, '$_root/Photos'), [
          '$_root/Photos/.DS_Store',
        ]);
        await disk.deleteFile('$_root/.cellar/$formatMarkName');
        notices.clear();
        final second = fileSystemBackendWithSeams(
          _root,
          os: disk,
          onNotice: notices.add,
        );
        addTearDown(second.dispose);
        await listAll(second, '');
        expect(notices, isEmpty);
      });

      test('a second open renames nothing', () async {
        await _writeOldStore(disk);
        final first = fileSystemBackendWithSeams(_root, os: disk);
        expect(await first.read('v1.'), _bytes('v1'));
        await first.dispose();
        final after = await _paths(disk, _root);
        final second = fileSystemBackendWithSeams(_root, os: disk);
        addTearDown(second.dispose);
        expect(await second.read('v1.'), _bytes('v1'));
        expect(await _paths(disk, _root), after);
      });

      test(
        'a store with nothing plain changes no byte on a read-only open',
        () async {
          await disk.createFolder(_root);
          await disk.writeFile('$_root/aa', _bytes('lower'));
          await disk.writeFile('$_root/a!a', _bytes('upper'));
          await disk.createFolder('$_root/!photos');
          await disk.writeFile('$_root/!photos/!img_1.!j!p!g', _bytes('photo'));
          // A bucket's record under a folder, by its escaped name.
          await disk.writeFile('$_root/!photos/!_2ecellar-state', _bytes('{}'));
          final before = await _contents(disk, _root);
          final backend = fileSystemBackendWithSeams(_root, os: disk);
          addTearDown(backend.dispose);
          expect(await backend.read('aa'), _bytes('lower'));
          expect(await backend.read('aA'), _bytes('upper'));
          expect(await _contents(disk, _root), before);
          expect(
            await _paths(disk, _root),
            [
              for (final path in before.keys) path,
              ...await _folders(disk, _root),
            ]..sort(),
          );
        },
      );
    });
  }
}

/// The folders under [folder], recursively, sorted.
Future<List<String>> _folders(VolatileFileSystem disk, String folder) async {
  final folders = [
    for (final entry in await disk.listFolder(folder, recursive: true).toList())
      if (!entry.isFile) entry.path,
  ]..sort();
  return folders;
}
