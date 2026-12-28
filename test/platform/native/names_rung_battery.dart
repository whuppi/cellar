/// Holds the names rung: a store an earlier build wrote, with its names plain,
/// opens with every key readable and the list exact, a second open renames
/// nothing, and a store with nothing plain changes no byte on open.
///
/// Every case runs on a disk that folds case and on one that keeps names exact.
/// The cases only an exact disk can hold (`aa` beside `aA`, the escaped `a!a`
/// beside the plain `aA`) run on the exact one.
library;

import 'dart:convert';
import 'dart:io' show File, FileSystemException, OSError;
import 'dart:typed_data';

import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:cellar/src/backends/file_system/format/file_system_format.dart'
    show
        fileSystemFormatVersion,
        formatMarkName,
        formatMarkTempName,
        writeFileSystemFormatMark;
import 'package:cellar/src/backends/file_system/format/file_system_names_rung.dart';
import 'package:cellar/src/backends/file_system/os/spec_checked_os.dart'
    show SpecCheckedFileSystemOs;
import 'package:cellar/src/contract/durability.dart';
import 'package:cellar/src/contract/errors.dart' show ObjectNotFoundError;
import 'package:cellar/src/contract/errors.dart' show StoreOpenError;
import 'package:cellar/src/contract/materialized_object.dart'
    show MaterializedFile;
import 'package:cellar/src/contract/write_options.dart';
import 'package:cellar/src/format/record_check.dart' show Carried;
import 'package:cellar/src/testing/kit/list_all.dart';
import 'package:test/test.dart';
import 'package:cellar/src/backends/file_system/store/commit_gate.dart'
    show mayChangeForTesting;

import '../../harness/temp_dir.dart';
import '../../harness/volatile_file_system.dart';

/// The bucket of every case.
/// The base of the cases: the cellar form, and the base as the backend is
/// given it. Each group's setUp sets them for its style.
String _root = '/store';
String _rootArg = '/store';
bool _windows = false;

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
  final old = '$_root/!photos';
  final again = '$_root/Photos';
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
  final probe = VolatileFileSystem(foldsCase: folds, windowsStyle: _windows);
  final old = await arrange(probe);
  final modified = {
    for (final object in old)
      object.key: (await probe.statFile(object.path))!.modified,
  };
  probe.settle();
  final before = probe.mutations;
  await listAll(fileSystemBackendWithSeams(_rootArg, os: probe), '');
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
    final disk = VolatileFileSystem(foldsCase: folds, windowsStyle: _windows);
    await arrange(disk);
    disk.settle();
    disk.failAt(kill);
    await expectLater(
      listAll(fileSystemBackendWithSeams(_rootArg, os: disk), ''),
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
  final fresh = fileSystemBackendWithSeams(_rootArg, os: state);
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
  await rung.renameAll(
    mayChangeForTesting(SpecCheckedFileSystemOs(disk, base: _root)),
  );

  await disk.createFolder('$_root/.cellar');
  await writeFileSystemFormatMark(
    mayChangeForTesting(SpecCheckedFileSystemOs(disk, base: _root)),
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
  bool renameKeeps = false,
  bool pairs = false,
}) async {
  final probe = VolatileFileSystem(
    foldsCase: folds,
    renameKeeps: renameKeeps,
    windowsStyle: _windows,
  );
  final objects = await arrange(probe);
  probe.settle();
  final before = probe.mutations;
  await _rungAct(probe);
  final points = probe.mutations - before;
  expect(points, greaterThan(0), reason: 'the rung made no mutation');
  for (final state in probe.crashStates()) {
    await _checkState(state, objects, pairs, 'after the rung');
  }
  for (var kill = 1; kill <= points; kill++) {
    final disk = VolatileFileSystem(
      foldsCase: folds,
      renameKeeps: renameKeeps,
      windowsStyle: _windows,
    );
    await arrange(disk);
    disk.settle();
    disk.failAt(kill);
    await expectLater(
      _rungAct(disk),
      throwsA(isA<SimulatedCrash>()),
      reason: 'the rung survived a kill at mutation $kill of $points',
    );
    for (final state in disk.crashStates()) {
      await _checkState(
        state,
        objects,
        pairs,
        'a kill at mutation $kill of the rung',
      );
    }
  }
}

/// A state of the rung: its mark holds no plain name, and with [pairs] the next
/// open reads every object of [objects] with its content type and metadata.
Future<void> _checkState(
  VolatileFileSystem state,
  List<_Old> objects,
  bool pairs,
  String at,
) async {
  await _checkMark(state, at);
  if (!pairs) return;
  final backend = fileSystemBackendWithSeams(_rootArg, os: state);
  try {
    await _expectPairs(backend, objects, at: 'the next open, $at');
  } finally {
    await backend.dispose();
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

/// The files a system that drops trailing dots kept for keys that end in them:
/// the body without the dots, the sidecar as it was written.
void _registerDroppedDots() {
  Future<List<_Old>> dotted(VolatileFileSystem disk) async {
    disk.dropsTrailingDots = true;
    await disk.createFolder('$_root/Tracks');
    Future<_Old> one(String folder, String key, String file) async {
      final path = '$_root/$folder$file';
      await disk.writeFile(path, _bytes('body of $folder$key'));
      await disk.writeFile(
        '$_root/$folder$key.meta.json',
        _sidecar({'k': key}),
      );
      return (
        key: '$folder$key',
        path: path,
        body: 'body of $folder$key',
        metadata: {'k': key},
      );
    }

    return [
      await one('', 'v1.', 'v1'),
      await one('', 'Mr...', 'Mr'),
      await one('Tracks/', 'a.b.', 'a.b'),
    ];
  }

  for (final folds in [true, false]) {
    final volume = folds ? 'folding' : 'case-exact';
    test('a key that lost its trailing dots on a $volume disk is found under '
        'them, whole, at every cut of the open', () async {
      await _everyCut(folds: folds, arrange: dotted);
    });
  }

  test('a refused rename keeps the object whole for the run, and the next open '
      'moves it', () async {
    final disk = VolatileFileSystem(foldsCase: true, windowsStyle: _windows);
    final old = await dotted(disk);
    final path = '$_root/v1';
    disk.refuseRename(path, _refusalOf(path));
    final first = fileSystemBackendWithSeams(_rootArg, os: disk);
    for (final object in old) {
      expect(await first.read(object.key), _bytes(object.body));
      expect((await first.head(object.key))?.metadata, object.metadata);
    }
    await first.dispose();
    disk.allowRename(path);
    final next = fileSystemBackendWithSeams(_rootArg, os: disk);
    addTearDown(next.dispose);
    for (final object in old) {
      expect(await next.read(object.key), _bytes(object.body));
      expect((await next.head(object.key))?.metadata, object.metadata);
    }
    expect(await _plainNames(disk), 0);
  });

  // Each case: the files beside the body `v1`, and why the body stays `v1`.
  for (final (what, others, drops) in [
    ('no sidecar proves nothing', <String>[], true),
    (
      'its own sidecar and a dotted one',
      ['v1.meta.json', 'v1..meta.json'],
      true,
    ),
    ('two dotted sidecars', ['v1..meta.json', 'v1...meta.json'], true),
    ('a file with the dot is there', ['v1.', 'v1..meta.json'], true),
    ('the name of the dotted key is taken', ['v1.!', 'v1..meta.json'], true),
    ('the system keeps trailing dots', ['v1..meta.json'], false),
  ]) {
    test('a body stays under its own name: $what', () async {
      final disk = VolatileFileSystem(foldsCase: true, windowsStyle: _windows)
        ..dropsTrailingDots = drops;
      await disk.createFolder(_root);
      await disk.writeFile('$_root/v1', _bytes('plain'));
      // A name that makes the rung run whatever the case holds.
      await disk.writeFile('$_root/Other', _bytes('other'));
      for (final name in others) {
        await disk.writeFile(
          '$_root/$name',
          name.endsWith('.json') ? _sidecar({'of': name}) : _bytes('of $name'),
        );
      }
      final backend = fileSystemBackendWithSeams(_rootArg, os: disk);
      addTearDown(backend.dispose);
      expect(await backend.read('v1'), _bytes('plain'));
      final keys = [for (final info in await listAll(backend, '')) info.key];
      expect(keys, contains('v1'));
      final hasDotted = others.any((name) => name == 'v1.' || name == 'v1.!');
      expect(keys.contains('v1.'), hasDotted);
      if (hasDotted) {
        expect(
          await backend.read('v1.'),
          _bytes('of ${others.firstWhere((name) => !name.endsWith('.json'))}'),
        );
      }
    });
  }
}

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

/// The refusal a rename of [path] raises, as the tests compare it.
FileSystemException _refusalOf(String path) => FileSystemException(
  'Permission denied',
  path,
  const OSError('Permission denied', 13),
);

/// A failure that names the refused rename.
Matcher _namesRefusal() => throwsA(
  predicate(
    (error) => '$error'.contains('Permission denied'),
    'a failure that names the refused rename',
  ),
);

/// The files under [folder] with a name no stranger has, sorted. A folder
/// that is missing has none.
Future<List<String>> _filesUnder(VolatileFileSystem disk, String folder) async {
  if (!await disk.folderExists(folder)) return [];
  final files = [
    for (final entry in await disk.listFolder(folder, recursive: true).toList())
      if (entry.isFile && !entry.path.split('/').last.startsWith('.'))
        entry.path,
  ]..sort();
  return files;
}

/// The store of the guard cases: `aA` plain with its sidecar. On a disk that
/// keeps names exact, also a real `aa` beside it, which no folding disk holds.
Future<List<_Old>> _writeGuard(VolatileFileSystem disk) async {
  await disk.createFolder(_root);
  await _put(disk, '$_root/aA', 'kept-bytes', {'a': '1'});
  if (!disk.foldsCase) await disk.writeFile('$_root/aa', _bytes('lower-bytes'));
  return [
    (key: 'aA', path: '$_root/aA', body: 'kept-bytes', metadata: {'a': '1'}),
  ];
}

/// The mutations [act] makes on [disk].
Future<int> _mutationsOf(
  VolatileFileSystem disk,
  Future<void> Function() act,
) async {
  disk.settle();
  final before = disk.mutations;
  await act();
  return disk.mutations - before;
}

/// Checks one state of a cut, opened afresh with the refusal gone: every key
/// reads its bytes, metadata and lastModified. A key in [mayBeGone] may be
/// absent, and no other key may be. The list holds the keys that are present
/// and no other; no plain name is left.
Future<void> _checkLegal(
  VolatileFileSystem state,
  List<_Old> old,
  Map<String, DateTime> modified,
  String at, {
  Set<String> mayBeGone = const {},
}) async {
  final fresh = fileSystemBackendWithSeams(_rootArg, os: state);
  addTearDown(fresh.dispose);
  final listed = [for (final info in await listAll(fresh, '')) info.key];
  final known = {for (final object in old) object.key};
  expect(
    [
      for (final key in listed)
        if (!known.contains(key)) key,
    ],
    isEmpty,
    reason: 'a key that is no object of the store, $at',
  );
  for (final object in old) {
    final info = await fresh.head(object.key);
    expect(
      listed.contains(object.key),
      info != null,
      reason: 'the list of ${object.key}, $at',
    );
    if (info == null) {
      expect(
        mayBeGone.contains(object.key),
        isTrue,
        reason: '${object.key} is missing, $at',
      );
      continue;
    }
    expect(
      await fresh.read(object.key),
      _bytes(object.body),
      reason: 'the bytes of ${object.key}, $at',
    );
    expect(
      info.metadata,
      object.metadata,
      reason: 'the metadata of ${object.key}, $at',
    );
    expect(
      info.lastModified,
      modified[object.key],
      reason: 'lastModified of ${object.key}, $at',
    );
  }
  expect(await _plainNames(state), 0, reason: 'a plain name after open, $at');
}

/// The names the list of an unfinished merge shows, the walk and a deletion of
/// the whole store leave.
/// The one notice of an open that leaves names kept says how many: the count of
/// the failure set the disk shows after it.
void _registerNotice() {
  for (final folds in [true, false]) {
    final volume = folds ? 'folding' : 'case-exact';
    test(
      'a refused open on a $volume disk gives one notice with the count of the '
      'names kept',
      () async {
        final disk = VolatileFileSystem(
          foldsCase: folds,
          windowsStyle: _windows,
        );
        await _writeOldStore(disk);
        disk.settle();
        disk.refuseRename('$_root/aA', _refusalOf('$_root/aA'));
        final notices = <String>[];
        final backend = fileSystemBackendWithSeams(
          _rootArg,
          os: disk,
          onNotice: (notice) => notices.add(notice.message),
        );
        addTearDown(backend.dispose);
        await listAll(backend, '');
        final kept = await FileSystemNamesRung(
          os: SpecCheckedFileSystemOs(disk, base: _root),
          folder: _root,
          durability: Durability.relaxed,
        ).keptNames();
        expect(kept, isNotEmpty);
        final stay = [
          for (final n in notices)
            if (n.contains('names stay')) n,
        ];
        expect(stay, hasLength(1), reason: 'the notices: $notices');
        expect(stay.single, contains('cellar: ${kept.length} names stay'));
      },
    );
  }
}

void _registerListingProof() {
  for (final folds in [true, false]) {
    final volume = folds ? 'folding' : 'case-exact';
    test(
      'an unfinished merge on a $volume disk: the list and the walk give the '
      'same exact keys, and deleting the whole store leaves no object file in '
      'either folder',
      () async {
        final disk = VolatileFileSystem(
          foldsCase: folds,
          windowsStyle: _windows,
        );
        final old = await _writeMerged(disk);
        disk.settle();
        disk.refuseRename(
          '$_root/Photos/IMG_1.JPG',
          _refusalOf('$_root/Photos/IMG_1.JPG'),
        );
        final backend = fileSystemBackendWithSeams(_rootArg, os: disk);
        addTearDown(backend.dispose);
        final keys = [for (final object in old) object.key]..sort();
        expect(
          [for (final info in await listAll(backend, '')) info.key]..sort(),
          keys,
        );
        expect(
          [for (final entry in await backend.walk('').toList()) entry.key]
            ..sort(),
          keys,
        );
        await backend.deletePrefix('');
        expect(await listAll(backend, ''), isEmpty);
        expect(await _filesUnder(disk, '$_root/Photos'), isEmpty);
        expect(await _filesUnder(disk, '$_root/!photos'), isEmpty);
      },
    );
  }
}

/// A store whose folder `Photos` lies in two folders: `Photos/kept` in the
/// canonical `!photos`, and `Photos/IMG_1.JPG` in the old `Photos`, whose
/// rename is refused, so it keeps its plain name.
Future<List<_Old>> _writeTwoFolders(VolatileFileSystem disk) async {
  final kept = '$_root/!photos/kept';
  final plain = '$_root/Photos/IMG_1.JPG';
  await disk.createFolder('$_root/!photos');
  await disk.createFolder('$_root/Photos');
  await _put(disk, kept, 'kept', {'k': '1'});
  await _put(disk, plain, 'plain', {'n': '1'});
  disk
    ..settle()
    ..refuseRename(plain, _refusalOf(plain));
  return [
    (key: 'Photos/kept', path: kept, body: 'kept', metadata: {'k': '1'}),
    (key: 'Photos/IMG_1.JPG', path: plain, body: 'plain', metadata: {'n': '1'}),
  ];
}

/// A prefix delete of a folder that lies in two folders on the disk takes the
/// objects of both: one left behind would be listed again at the next open,
/// which renames it.
void _registerDeleteOverTwoFolders() {
  for (final folds in [true, false]) {
    final volume = folds ? 'folding' : 'case-exact';
    for (final prefix in ['Photos/', '']) {
      test('deletePrefix("$prefix") of a folder in two folders on a $volume '
          'disk leaves no file, and no key at the next open', () async {
        final disk = VolatileFileSystem(
          foldsCase: folds,
          windowsStyle: _windows,
        );
        final old = await _writeTwoFolders(disk);
        final backend = fileSystemBackendWithSeams(_rootArg, os: disk);
        expect(
          [for (final info in await listAll(backend, '')) info.key]..sort(),
          [for (final object in old) object.key]..sort(),
        );
        await backend.deletePrefix(prefix);
        await backend.dispose();
        expect(await _filesUnder(disk, '$_root/Photos'), isEmpty);
        expect(await _filesUnder(disk, '$_root/!photos'), isEmpty);
        disk.allowRename('$_root/Photos/IMG_1.JPG');
        final next = fileSystemBackendWithSeams(_rootArg, os: disk);
        addTearDown(next.dispose);
        expect(await listAll(next, ''), isEmpty);
      });
    }

    test('a deletePrefix that returned stays done after a power cut, for a '
        'folder in two folders on a $volume disk', () async {
      final disk = VolatileFileSystem(foldsCase: folds, windowsStyle: _windows);
      await _writeTwoFolders(disk);
      final backend = fileSystemBackendWithSeams(_rootArg, os: disk);
      await listAll(backend, '');
      disk.settle();
      await backend.deletePrefix('Photos/');
      for (final state in disk.crashStates()) {
        final fresh = fileSystemBackendWithSeams(_rootArg, os: state);
        expect(await listAll(fresh, ''), isEmpty);
        await fresh.dispose();
      }
    });

    test('a power cut during deletePrefix of a folder in two folders on a '
        '$volume disk leaves each object whole or gone', () async {
      Future<(VolatileFileSystem, FileSystemBackend, List<_Old>)> open() async {
        final disk = VolatileFileSystem(
          foldsCase: folds,
          windowsStyle: _windows,
        );
        final old = await _writeTwoFolders(disk);
        final backend = fileSystemBackendWithSeams(_rootArg, os: disk);
        await listAll(backend, '');
        disk.settle();
        return (disk, backend, old);
      }

      Future<void> check(
        VolatileFileSystem state,
        List<_Old> old,
        String at, {
        required bool returned,
      }) async {
        final fresh = fileSystemBackendWithSeams(_rootArg, os: state);
        final listed = {
          for (final info in await listAll(fresh, '')) info.key: info,
        };
        for (final object in old) {
          final info = listed.remove(object.key);
          if (info == null) continue;
          expect(returned, isFalse, reason: '${object.key} is back, $at');
          expect(
            info.metadata,
            object.metadata,
            reason: '${object.key} lost its metadata, $at',
          );
          expect(await fresh.read(object.key), _bytes(object.body));
        }
        expect(listed, isEmpty, reason: 'keys nobody wrote, $at');
        await fresh.dispose();
      }

      final (probe, probed, old) = await open();
      final before = probe.mutations;
      await probed.deletePrefix('Photos/');
      final points = probe.mutations - before;
      expect(points, greaterThan(0));
      for (final state in probe.crashStates()) {
        await check(state, old, 'after the call', returned: true);
      }
      for (var kill = 1; kill <= points; kill++) {
        final (disk, backend, _) = await open();
        disk.failAt(kill);
        await expectLater(
          backend.deletePrefix('Photos/'),
          throwsA(isA<SimulatedCrash>()),
        );
        for (final state in disk.crashStates()) {
          await check(state, old, 'at mutation $kill', returned: false);
        }
      }
    });
  }
}

/// Every rename refused as full from the k-th on, for every k of the open.
void _registerFullFrom() {
  for (final folds in [true, false]) {
    final volume = folds ? 'folding' : 'case-exact';
    for (final (arrange, what) in [
      (_writeOldStore, 'the 1.0.0 store'),
      (_writeMerged, 'a folder made again'),
    ]) {
      test(
        '$what on a $volume disk: every rename refused as full from the k-th on, '
        'for every k: the open stops there, the reads, the list and a delete '
        'work, no mark; with room, a write works and the next open renames '
        'everything and marks',
        () async {
          final probe = VolatileFileSystem(
            foldsCase: folds,
            windowsStyle: _windows,
          );
          final old = await arrange(probe);
          final modified = {
            for (final object in old)
              object.key: (await probe.statFile(object.path))!.modified,
          };
          probe.settle();
          await listAll(fileSystemBackendWithSeams(_rootArg, os: probe), '');
          // The open's last rename writes the mark; a mark that cannot be written
          // is covered by its own test, so the names' renames are the ones cut.
          final total = probe.renameCalls;
          final namesTotal = await probe.fileExists(_markPath)
              ? total - 1
              : total;
          expect(namesTotal, greaterThan(0));
          for (var k = 1; k <= namesTotal; k++) {
            final disk = VolatileFileSystem(
              foldsCase: folds,
              windowsStyle: _windows,
            );
            await arrange(disk);
            disk.settle();
            disk.fullFrom(k);
            final backend = fileSystemBackendWithSeams(_rootArg, os: disk);
            final at = 'no room from rename $k of $namesTotal';
            final deleted = <String>{};
            final written = <String>{};
            await _expectKeys(
              backend,
              old,
              modified,
              deleted: deleted,
              written: written,
              at: 'after the open, $at',
            );
            expect(
              disk.renameCalls,
              k,
              reason: 'the phases go on past a full rename, $at',
            );
            await _noMarkWhilePlain(disk, at);
            final victim = old.first.key;
            await backend.delete(victim);
            deleted.add(victim);
            await _expectKeys(
              backend,
              old,
              modified,
              deleted: deleted,
              written: written,
              at: 'after the delete, $at',
            );
            await _noMarkWhilePlain(disk, at);
            disk.room();
            await backend.write('after-room', _bytes('later'));
            written.add('after-room');
            expect(utf8.decode(await backend.read('after-room')), 'later');
            await backend.dispose();
            final next = fileSystemBackendWithSeams(_rootArg, os: disk);
            await _expectKeys(
              next,
              old,
              modified,
              deleted: deleted,
              written: written,
              at: 'the next open, $at',
            );
            expect(
              await _plainNames(disk),
              0,
              reason: 'a plain name after the next open, $at',
            );
            expect(
              await disk.fileExists(_markPath),
              isTrue,
              reason: 'no mark after the next open, $at',
            );
            await next.dispose();
          }
        },
      );
    }
  }
}

/// The guard through the backend: `aA` kept under a refused rename, and the key
/// `aa` read, listed, deleted and written around it. `aA` never changes.
void _registerGuardThroughBackend() {
  for (final folds in [true, false]) {
    final volume = folds ? 'folding' : 'case-exact';
    test(
      'the guard on a $volume disk: aA kept, aa read, head, listed, deleted and '
      'written, refused then allowed, and aA keeps its bytes and metadata',
      () async {
        final disk = VolatileFileSystem(
          foldsCase: folds,
          windowsStyle: _windows,
        );
        final old = await _writeGuard(disk);
        final modified = {'aA': (await disk.statFile('$_root/aA'))!.modified};
        disk.settle();
        disk.refuseRename('$_root/aA', _refusalOf('$_root/aA'));
        final backend = fileSystemBackendWithSeams(_rootArg, os: disk);
        addTearDown(backend.dispose);
        await _expectKeys(
          backend,
          old,
          modified,
          deleted: {},
          written: folds ? {} : {'aa'},
          at: 'the open',
        );
        if (folds) {
          expect(await backend.head('aa'), isNull);
          await expectLater(
            backend.read('aa'),
            throwsA(isA<ObjectNotFoundError>()),
          );
          expect(
            [for (final info in await listAll(backend, '')) info.key],
            ['aA'],
          );
          await backend.delete('aa');
          await expectLater(backend.write('aa', _bytes('w')), _namesRefusal());
          await _expectKeys(
            backend,
            old,
            modified,
            deleted: {},
            written: {},
            at: 'after the refused write',
          );
          disk.allowRename('$_root/aA');
          await backend.write('aa', _bytes('w'));
          expect(utf8.decode(await backend.read('aa')), 'w');
          await _expectKeys(
            backend,
            old,
            modified,
            deleted: {},
            written: {'aa'},
            at: 'after the allowed write',
          );
        } else {
          expect((await backend.head('aa'))?.metadata, isEmpty);
          expect(utf8.decode(await backend.read('aa')), 'lower-bytes');
          await backend.write('aa', _bytes('w2'));
          expect(utf8.decode(await backend.read('aa')), 'w2');
          await _expectKeys(
            backend,
            old,
            modified,
            deleted: {},
            written: {'aa'},
            at: 'after the write beside the refusal',
          );
          await backend.delete('aa');
          await expectLater(
            backend.read('aa'),
            throwsA(isA<ObjectNotFoundError>()),
          );
          await expectLater(backend.write('aa', _bytes('w')), _namesRefusal());
          await _expectKeys(
            backend,
            old,
            modified,
            deleted: {},
            written: {},
            at: 'after the refused write',
          );
          disk.allowRename('$_root/aA');
          await backend.write('aa', _bytes('w'));
          expect(utf8.decode(await backend.read('aa')), 'w');
          await _expectKeys(
            backend,
            old,
            modified,
            deleted: {},
            written: {'aa'},
            at: 'after the allowed write',
          );
        }
      },
    );
  }
}

/// One backend holds the kept name; the refusal is gone; a second backend opens
/// and finishes the rename; the first then reads, writes, lists and deletes.
void _registerTwoBackends() {
  for (final folds in [true, false]) {
    final volume = folds ? 'folding' : 'case-exact';
    test(
      'two backends on a $volume disk: the first holds the kept names, the '
      'second finishes the rename at its open, and the first serves every key',
      () async {
        final disk = VolatileFileSystem(
          foldsCase: folds,
          windowsStyle: _windows,
        );
        final old = await _writeOldStore(disk);
        final modified = {
          for (final object in old)
            object.key: (await disk.statFile(object.path))!.modified,
        };
        disk.settle();
        disk.refuseRename('$_root/aA', _refusalOf('$_root/aA'));
        final first = fileSystemBackendWithSeams(_rootArg, os: disk);
        addTearDown(first.dispose);
        await listAll(first, '');
        disk.allowRename('$_root/aA');
        final second = fileSystemBackendWithSeams(_rootArg, os: disk);
        addTearDown(second.dispose);
        await listAll(second, '');
        await _expectKeys(
          first,
          old,
          modified,
          deleted: {},
          written: {},
          at: 'the first after the second opened',
        );
        await first.write('new-key', _bytes('n'));
        expect(utf8.decode(await first.read('new-key')), 'n');
        for (final object in old) {
          await first.delete(object.key);
        }
        await _expectKeys(
          first,
          old,
          modified,
          deleted: {for (final object in old) object.key},
          written: {'new-key'},
          at: 'after the first deleted every key',
        );
      },
    );
  }
}

/// A kept folder through the backend: its reads, writes and moves in and out,
/// and its deletes, with every failure naming the refused rename.
void _registerKeptFolder() {
  for (final folds in [true, false]) {
    final volume = folds ? 'folding' : 'case-exact';
    test(
      'a kept folder on a $volume disk: read, write, copy and move in and out, '
      'replaceMetadata, materialize, readStream, deletePrefix of a part and of '
      'the folder',
      () async {
        final disk = VolatileFileSystem(
          foldsCase: folds,
          windowsStyle: _windows,
        );
        final base = await _writeOldStore(disk);
        await disk.createFolder('$_root/out');
        await _put(disk, '$_root/Photos/keep2', 'k2', {'m': '2'});
        await _put(disk, '$_root/Photos/Other', 'o', {});
        final old = [
          ...base,
          (
            key: 'Photos/keep2',
            path: '$_root/Photos/keep2',
            body: 'k2',
            metadata: {'m': '2'},
          ),
          (
            key: 'Photos/Other',
            path: '$_root/Photos/Other',
            body: 'o',
            metadata: <String, String>{},
          ),
        ];
        final modified = {
          for (final object in old)
            object.key: (await disk.statFile(object.path))!.modified,
        };
        disk.settle();
        disk.refuseRename('$_root/Photos', _refusalOf('$_root/Photos'));
        final backend = fileSystemBackendWithSeams(_rootArg, os: disk);
        addTearDown(backend.dispose);
        await _expectKeys(
          backend,
          old,
          modified,
          deleted: {},
          written: {},
          at: 'the open',
        );
        final temps = [
          for (final path in await _paths(disk, _root))
            if (path.contains('cellar_write')) path,
        ];
        await expectLater(
          backend.write('Photos/IMG_1.JPG', _bytes('new')),
          _namesRefusal(),
        );
        expect(
          [
            for (final path in await _paths(disk, _root))
              if (path.contains('cellar_write')) path,
          ],
          temps,
          reason: 'a temp left by the refused write',
        );
        await _expectKeys(
          backend,
          old,
          modified,
          deleted: {},
          written: {},
          at: 'after the refused write',
        );
        await backend.copy('Photos/IMG_1.JPG', 'out/copy');
        expect(utf8.decode(await backend.read('out/copy')), 'photo');
        await expectLater(
          backend.copy('out/copy', 'Photos/copied'),
          _namesRefusal(),
        );
        await expectLater(
          backend.capabilities.mover!.move('out/copy', 'Photos/moved'),
          _namesRefusal(),
        );
        expect(
          utf8.decode(await backend.read('out/copy')),
          'photo',
          reason: 'the source of a refused copy or move',
        );
        await expectLater(
          backend.replaceMetadata('Photos/IMG_1.JPG', metadata: {'k': 'z'}),
          _namesRefusal(),
        );
        expect((await backend.head('Photos/IMG_1.JPG'))?.metadata, {'k': 'v'});
        final streamed = await backend
            .readStream('Photos/IMG_1.JPG')
            .expand((c) => c)
            .toList();
        expect(utf8.decode(Uint8List.fromList(streamed)), 'photo');
        final handle = await backend.capabilities.materializer!.materialize(
          'Photos/IMG_1.JPG',
        );
        expect(
          utf8.decode(await disk.readFile((handle as MaterializedFile).path)),
          'photo',
        );
        await handle.dispose();
        await backend.capabilities.mover!.move('Photos/Other', 'out/other');
        expect(utf8.decode(await backend.read('out/other')), 'o');
        await backend.deletePrefix('Photos/keep');
        await expectLater(
          backend.read('Photos/keep2'),
          throwsA(isA<ObjectNotFoundError>()),
        );
        expect(utf8.decode(await backend.read('Photos/IMG_1.JPG')), 'photo');
        await backend.delete('Photos/IMG_1.JPG');
        await expectLater(
          backend.read('Photos/IMG_1.JPG'),
          throwsA(isA<ObjectNotFoundError>()),
        );
        await backend.deletePrefix('Photos');
        expect([
          for (final info in await listAll(backend, 'Photos')) info.key,
        ], isEmpty);
      },
    );
  }
}

/// A kill at each mutation of the open, of a write and of a delete of the victim
/// key, with one name refused: every state reads one of its legal values, whole,
/// with its own metadata, and a new open with the refusal gone finishes.
void _registerKillsOnRefused() {
  for (final folds in [true, false]) {
    final volume = folds ? 'folding' : 'case-exact';
    for (final (refused, victim, what) in [
      ('aA', 'aA', 'a body'),
      ('aA.meta.json', 'aA', 'a sidecar'),
      ('Photos', 'Photos/IMG_1.JPG', 'a folder'),
    ]) {
      test(
        '$what refused on a $volume disk: a kill at each mutation of the open, '
        'of a write and of a delete of $victim, each state reads its legal '
        'values, and the next open with the refusal gone finishes',
        () async {
          final path = '$_root/$refused';
          Future<(VolatileFileSystem, List<_Old>, Map<String, DateTime>)>
          arranged() async {
            final disk = VolatileFileSystem(
              foldsCase: folds,
              windowsStyle: _windows,
            );
            final old = await _writeOldStore(disk);
            final modified = {
              for (final object in old)
                object.key: (await disk.statFile(object.path))!.modified,
            };
            disk.settle();
            disk.refuseRename(path, _refusalOf(path));
            return (disk, old, modified);
          }

          final (probe, old, modified) = await arranged();
          final openPoints = await _mutationsOf(
            probe,
            () => listAll(fileSystemBackendWithSeams(_rootArg, os: probe), ''),
          );
          expect(openPoints, greaterThan(0));
          for (var kill = 1; kill <= openPoints; kill++) {
            final (disk, _, _) = await arranged();
            disk.failAt(kill);
            await expectLater(
              listAll(fileSystemBackendWithSeams(_rootArg, os: disk), ''),
              throwsA(isA<SimulatedCrash>()),
              reason: 'the open survived a kill at mutation $kill',
            );
            for (final state in disk.oneOffStates()) {
              await _checkLegal(
                state,
                old,
                modified,
                'a kill at mutation $kill of the open, $what refused',
              );
            }
          }
          final writeProbe = await arranged();
          final writeBackend = fileSystemBackendWithSeams(
            _rootArg,
            os: writeProbe.$1,
          );
          await listAll(writeBackend, '');
          final writePoints = await _mutationsOf(
            writeProbe.$1,
            () => expectLater(
              writeBackend.write(victim, _bytes('new')),
              _namesRefusal(),
            ),
          );
          for (var kill = 1; kill <= writePoints; kill++) {
            final (disk, _, _) = await arranged();
            final backend = fileSystemBackendWithSeams(_rootArg, os: disk);
            await listAll(backend, '');
            disk.settle();
            disk.failAt(kill);
            await expectLater(
              backend.write(victim, _bytes('new')),
              throwsA(isA<SimulatedCrash>()),
              reason: 'the write survived a kill at mutation $kill',
            );
            for (final state in disk.oneOffStates()) {
              await _checkLegal(
                state,
                old,
                modified,
                'a kill at mutation $kill of a write of $victim, $what refused',
              );
            }
          }
          final deleteProbe = await arranged();
          final deleteBackend = fileSystemBackendWithSeams(
            _rootArg,
            os: deleteProbe.$1,
          );
          await listAll(deleteBackend, '');
          final deletePoints = await _mutationsOf(
            deleteProbe.$1,
            () => deleteBackend.delete(victim),
          );
          for (var kill = 1; kill <= deletePoints; kill++) {
            final (disk, _, _) = await arranged();
            final backend = fileSystemBackendWithSeams(_rootArg, os: disk);
            await listAll(backend, '');
            disk.settle();
            disk.failAt(kill);
            await expectLater(
              backend.delete(victim),
              throwsA(isA<SimulatedCrash>()),
              reason: 'the delete survived a kill at mutation $kill',
            );
            for (final state in disk.oneOffStates()) {
              await _checkLegal(
                state,
                old,
                modified,
                'a kill at mutation $kill of a delete of $victim, $what refused',
                mayBeGone: {victim},
              );
            }
          }
        },
      );
    }
  }
}

/// A disk whose first tombstone sweep fails: a step of the opening after the
/// names rung.
class _SweepFailsOnce extends VolatileFileSystem {
  _SweepFailsOnce({required super.foldsCase, super.windowsStyle});

  bool _failed = false;

  @override
  Future<void> sweepTombstones(
    String baseDir, {
    required bool Function(String path) isTombstone,
  }) async {
    if (!_failed) {
      _failed = true;
      throw FileSystemException('injected', baseDir);
    }
    return super.sweepTombstones(baseDir, isTombstone: isTombstone);
  }
}

/// Registers the names rung tests, on a folding disk and on an exact one.
/// A body and its sidecar written under two spellings of one name, the way a
/// disk that folds case leaves them. `Pq` with `pq.meta.json` is the shape a
/// disk keeping the old spelling leaves; `rs` with `Rs.meta.json` is the shape
/// a disk keeping the new spelling leaves. Both are under [under], a folder of
/// the bucket, or at the root when it is empty.
Future<List<_Old>> _writePairs(
  VolatileFileSystem disk, {
  String under = '',
}) async {
  final dir = under.isEmpty ? _root : '$_root/$under';
  final prefix = under.isEmpty ? '' : '$under/';
  await disk.createFolder(dir);
  await disk.writeFile('$dir/Pq', _bytes('old spelling'));
  await disk.writeFile('$dir/pq.meta.json', _sidecar({'m': '1'}));
  await disk.writeFile('$dir/rs', _bytes('new spelling'));
  await disk.writeFile('$dir/Rs.meta.json', _sidecar({'m': '2'}));
  disk.settle();
  return [
    (
      key: '${prefix}Pq',
      path: '$dir/Pq',
      body: 'old spelling',
      metadata: {'m': '1'},
    ),
    (
      key: '${prefix}rs',
      path: '$dir/rs',
      body: 'new spelling',
      metadata: {'m': '2'},
    ),
  ];
}

/// Every object of [objects] reads its body, and its head keeps its content
/// type and metadata.
Future<void> _expectPairs(
  FileSystemBackend backend,
  List<_Old> objects, {
  required String at,
}) async {
  for (final object in objects) {
    expect(
      await backend.read(object.key),
      _bytes(object.body),
      reason: '$at: ${object.key} reads its body',
    );
    final info = await backend.head(object.key);
    expect(
      info?.contentType,
      'text/plain',
      reason: '$at: ${object.key} keeps its content type',
    );
    expect(
      info?.metadata,
      object.metadata,
      reason: '$at: ${object.key} keeps its metadata',
    );
  }
}

void _registerCasePairs() {
  for (final keeps in [false, true]) {
    final spelling = keeps ? 'the new' : 'the old';
    for (final under in ['', 'My']) {
      final where = under.isEmpty ? 'at the root' : 'in a plain folder';
      test(
        'on a folding disk keeping $spelling spelling, a body and its sidecar '
        'in two spellings, $where: each object keeps its content type and '
        'metadata under the key its body spells',
        () async {
          final disk = VolatileFileSystem(
            foldsCase: true,
            renameKeeps: keeps,
            windowsStyle: _windows,
          );
          final objects = await _writePairs(disk, under: under);
          final backend = fileSystemBackendWithSeams(_rootArg, os: disk);
          try {
            await _expectPairs(backend, objects, at: 'the first open');
          } finally {
            await backend.dispose();
          }
        },
      );
    }
  }

  test('a refused rename of a pair leaves it plain for that open, and the next '
      'open renames it and keeps the metadata', () async {
    final disk = VolatileFileSystem(foldsCase: true, windowsStyle: _windows);
    final objects = await _writePairs(disk);
    disk.beforeRename = (from) async {
      if (from.endsWith('.meta.json')) {
        throw FileSystemException('refused by the test', from);
      }
    };
    final refused = fileSystemBackendWithSeams(_rootArg, os: disk);
    try {
      for (final object in objects) {
        expect(
          await refused.read(object.key),
          _bytes(object.body),
          reason: 'the refused open reads ${object.key}',
        );
      }
    } finally {
      await refused.dispose();
    }
    disk.beforeRename = null;
    final healed = fileSystemBackendWithSeams(_rootArg, os: disk);
    try {
      await _expectPairs(healed, objects, at: 'the next open');
    } finally {
      await healed.dispose();
    }
  });

  test(
    'on a case-exact disk the two spellings are strangers: nothing is paired '
    'or renamed',
    () async {
      final disk = VolatileFileSystem(windowsStyle: _windows);
      await disk.createFolder(_root);
      await disk.writeFile('$_root/Pq', _bytes('old spelling'));
      await disk.writeFile('$_root/pq.meta.json', _sidecar({'m': '1'}));
      disk.settle();
      final backend = fileSystemBackendWithSeams(_rootArg, os: disk);
      try {
        expect((await backend.head('Pq'))?.metadata, isEmpty);
      } finally {
        await backend.dispose();
      }
      expect(
        await disk.fileExists('$_root/Pq.meta.json'),
        isFalse,
        reason: 'no sidecar is renamed to the body\'s spelling',
      );
    },
  );

  for (final keeps in [false, true]) {
    test(
      'the pair phase on a folding disk keeping ${keeps ? 'the new' : 'the old'} '
      'spelling: a power cut over every state of the rung, with the pairs',
      () async {
        await _rungCut(
          folds: true,
          renameKeeps: keeps,
          arrange: (disk) => _writePairs(disk),
          pairs: true,
        );
      },
    );
  }
}

/// Registers the names-rung battery in the style given.
void registerNamesRungTests({bool windowsStyle = false}) {
  final style = windowsStyle ? 'Windows style' : 'POSIX style';
  group('names rung, $style', () {
    setUp(() {
      _rootArg = windowsStyle ? r'C:\Users\x\store' : '/store';
      _root = windowsStyle ? 'C:/Users/x/store' : '/store';
      _windows = windowsStyle;
    });
    _namesRungTests();
  });
}

void _namesRungTests() {
  _registerCasePairs();
  _registerDroppedDots();
  _registerListingProof();
  _registerNotice();
  _registerDeleteOverTwoFolders();
  _registerFullFrom();
  _registerGuardThroughBackend();
  _registerTwoBackends();
  _registerKeptFolder();
  _registerKillsOnRefused();
  _registerRealFolder();
  _registerKeptNamesOpen();
  _registerReadOnlyOpen();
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
        disk = VolatileFileSystem(foldsCase: folds, windowsStyle: _windows);
      });

      test('a 1.0.0 store opens: every key reads its bytes, metadata and '
          'lastModified', () async {
        final old = await _writeOldStore(disk);
        final modified = {
          for (final object in old)
            object.key: (await disk.statFile(object.path))!.modified,
        };
        final backend = fileSystemBackendWithSeams(_rootArg, os: disk);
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
        final backend = fileSystemBackendWithSeams(_rootArg, os: disk);
        addTearDown(backend.dispose);
        final listed = [for (final info in await listAll(backend, '')) info.key]
          ..sort();
        expect(listed, [for (final object in old) object.key]..sort());
      });

      test('a stranger and a write temp are left, and an orphan sidecar is '
          'neither a key nor kept under its plain name', () async {
        await _writeOldStore(disk);
        final backend = fileSystemBackendWithSeams(_rootArg, os: disk);
        addTearDown(backend.dispose);
        expect(await backend.exists('Orphan'), isFalse);
        expect(await disk.fileExists('$_root/Orphan.meta.json'), isFalse);
        expect(await disk.fileExists('$_root/.DS_Store'), isTrue);
        expect(await disk.readFile('$_root/.DS_Store'), _bytes('stranger'));
      });

      test('a folder named like a record is a stranger: a record is a '
          'file', () async {
        await _writeOldStore(disk);
        final inside = '$_root/.cellar-old/Photo.JPG';
        await disk.createFolder('$_root/.cellar-old');
        await disk.writeFile(inside, _bytes('stranger'));
        final backend = fileSystemBackendWithSeams(_rootArg, os: disk);
        addTearDown(backend.dispose);
        expect(await backend.exists('a'), isFalse);
        expect(await disk.readFile(inside), _bytes('stranger'));
        await backend.capabilities.clearer!.clear();
        expect(await disk.readFile(inside), _bytes('stranger'));
      });

      test(
        'a rung whose mark write fails leaves the names renamed and no mark, '
        'and the next open finishes and marks',
        () async {
          final refusing = _RefusesMarkDisk(
            foldsCase: folds,
            windowsStyle: _windows,
          );
          final old = await _writeOldStore(refusing);
          final mark = '$_root/.cellar/$formatMarkName';
          final first = fileSystemBackendWithSeams(_rootArg, os: refusing);
          for (final object in old) {
            expect(await first.read(object.key), _bytes(object.body));
          }
          await first.dispose();
          expect(await _plainNames(refusing), 0);
          expect(await refusing.fileExists(mark), isFalse);
          refusing.refuseMarks = false;
          final second = fileSystemBackendWithSeams(_rootArg, os: refusing);
          addTearDown(second.dispose);
          await second.write('new', _bytes('new'));
          expect(await refusing.fileExists(mark), isTrue);
          for (final object in old) {
            expect(await second.read(object.key), _bytes(object.body));
          }
        },
      );

      test('an older build used again after the upgrade: the next open finds '
          'what it wrote', () async {
        final first = fileSystemBackendWithSeams(_rootArg, os: disk);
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
        final second = fileSystemBackendWithSeams(_rootArg, os: disk);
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

      test('an opening that fails after the kept names are known asks for the '
          'renames again when it is run again', () async {
        final failing = _SweepFailsOnce(
          foldsCase: folds,
          windowsStyle: _windows,
        );
        final old = await _writeOldStore(failing);
        failing.refuseRename(
          '$_root/aA',
          FileSystemException('in use', '$_root/aA'),
        );
        final backend = fileSystemBackendWithSeams(_rootArg, os: failing);
        addTearDown(backend.dispose);
        await expectLater(
          backend.exists('aA'),
          throwsA(isA<StoreOpenError>().having((e) => e.key, 'key', 'aA')),
        );
        failing.allowRename('$_root/aA');
        for (final object in old) {
          expect(await backend.read(object.key), _bytes(object.body));
        }
        expect(
          [for (final info in await listAll(backend, '')) info.key]..sort(),
          [for (final object in old) object.key]..sort(),
        );
        expect(await _plainNames(failing), 0);
      });

      test('two instances that open an old store at once: one renames, the '
          'other waits, and both read every key', () async {
        final old = await _writeOldStore(disk);
        final notices = <String>[];
        final both = [
          for (var i = 0; i < 2; i++)
            fileSystemBackendWithSeams(
              _rootArg,
              os: disk,
              onNotice: (notice) => notices.add(notice.message),
            ),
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
          onNotice: (notice) => notices.add(notice.message),
          noticeEvery: 3,
        );
        expect(
          await rung.renameAll(
            mayChangeForTesting(SpecCheckedFileSystemOs(disk, base: _root)),
          ),
          7,
        );
        expect(notices, [
          'cellar: renaming the names an earlier build wrote plain: 7 objects and folders',
          'cellar: renamed 3 names so far',
          'cellar: renamed 6 names so far',
          'cellar: renamed 7 names',
        ]);
        expect(
          await rung.renameAll(
            mayChangeForTesting(SpecCheckedFileSystemOs(disk, base: _root)),
          ),
          0,
        );
        expect(notices, hasLength(4));
      });

      test('the notices of objects with metadata: the running number counts '
          'every rename and names no total, and the end comes once', () async {
        await disk.createFolder(_root);
        for (var i = 0; i < 3; i++) {
          await disk.writeFile('$_root/A$i', _bytes('x'));
          await disk.writeFile('$_root/A$i.meta.json', _sidecar({'n': '$i'}));
        }
        final notices = <String>[];
        await FileSystemNamesRung(
          os: SpecCheckedFileSystemOs(disk, base: _root),
          folder: _root,
          durability: Durability.relaxed,
          onNotice: (notice) => notices.add(notice.message),
          noticeEvery: 2,
        ).renameAll(
          mayChangeForTesting(SpecCheckedFileSystemOs(disk, base: _root)),
        );
        expect(notices.where((n) => n.contains(' of ')), isEmpty);
        expect(notices, [
          'cellar: renaming the names an earlier build wrote plain: 3 objects and folders',
          'cellar: renamed 2 names so far',
          'cellar: renamed 4 names so far',
          'cellar: renamed 6 names so far',
          'cellar: renamed 6 names',
        ]);
      });

      test('a merged folder that holds a stranger stays, with nothing else in '
          'it, and no later open counts it', () async {
        await _writeMerged(disk);
        final notices = <String>[];
        final first = fileSystemBackendWithSeams(
          _rootArg,
          os: disk,
          onNotice: (notice) => notices.add(notice.message),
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
          _rootArg,
          os: disk,
          onNotice: (notice) => notices.add(notice.message),
        );
        addTearDown(second.dispose);
        await listAll(second, '');
        expect(notices, isEmpty);
      });

      test('a second open renames nothing', () async {
        await _writeOldStore(disk);
        final first = fileSystemBackendWithSeams(_rootArg, os: disk);
        expect(await first.read('v1.'), _bytes('v1'));
        await first.dispose();
        final after = await _paths(disk, _root);
        final second = fileSystemBackendWithSeams(_rootArg, os: disk);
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
          final backend = fileSystemBackendWithSeams(_rootArg, os: disk);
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

/// The mark of the bucket, where a store that is marked keeps it.
String get _markPath => '$_root/.cellar/$formatMarkName';

/// The paths under the bucket that the rung would rename, each a name no key
/// gives.
Future<List<String>> _plainPaths(VolatileFileSystem disk) async {
  final plain = <String>[];
  for (final entry in await disk.listFolder(_root, recursive: true).toList()) {
    if (FileSystemNamesRung.looksPlain(entry)) plain.add(entry.path);
  }
  return plain;
}

/// A store with a plain name left has no mark: a mark is written only once the
/// names are all in their format.
Future<void> _noMarkWhilePlain(VolatileFileSystem disk, String at) async {
  if (await _plainNames(disk) == 0) return;
  expect(await disk.fileExists(_markPath), isFalse, reason: 'a mark, $at');
}

/// Every object of [old] that is not in [deleted] reads its bytes, metadata and
/// lastModified from [backend]; the keys of [written] are in the list too, and
/// the list is exact.
Future<void> _expectKeys(
  FileSystemBackend backend,
  List<_Old> old,
  Map<String, DateTime> modified, {
  required Set<String> deleted,
  required Set<String> written,
  required String at,
}) async {
  final live = [
    for (final object in old)
      if (!deleted.contains(object.key)) object,
  ];
  for (final object in live) {
    expect(
      await backend.read(object.key),
      _bytes(object.body),
      reason: 'the bytes of ${object.key}, $at',
    );
    final info = await backend.head(object.key);
    expect(info?.metadata, object.metadata, reason: '${object.key}, $at');
    expect(
      info?.lastModified,
      modified[object.key],
      reason: 'lastModified of ${object.key}, $at',
    );
  }
  expect(
    [for (final info in await listAll(backend, '')) info.key]..sort(),
    [for (final object in live) object.key, ...written]..sort(),
    reason: 'the list, $at',
  );
}

/// A disk that refuses the write of the format mark, as a full disk does, while
/// [refuseMarks] is set.
final class _RefusesMarkDisk extends VolatileFileSystem {
  _RefusesMarkDisk({required super.foldsCase, required super.windowsStyle});

  bool refuseMarks = true;

  @override
  Future<void> writeFile(String path, Uint8List bytes) async {
    final name = path.split('/').last;
    if (refuseMarks &&
        (name == formatMarkName || formatMarkTempName.hasMatch(name))) {
      throw FileSystemException('no room for the mark', path);
    }
    return super.writeFile(path, bytes);
  }
}

/// The names a store is refused one at a time: each plain name, alone, must
/// leave the open working, the keys readable, a write of the key that name
/// keeps refused and the rest of the store writable, and the next open finish
/// the rename and write the mark.
void _registerKeptNamesOpen() {
  test(
    'a key whose newer copy the rung could not move stays deleted: the older '
    'copy of the same name goes too',
    () async {
      final disk = VolatileFileSystem(foldsCase: true, windowsStyle: _windows);
      await _writeMerged(disk);
      disk.settle();
      final backend = fileSystemBackendWithSeams(_rootArg, os: disk);
      disk.refuseRename(
        '$_root/Photos/IMG_1.JPG',
        FileSystemException(
          'Permission denied',
          '$_root/Photos/IMG_1.JPG',
          const OSError('Permission denied', 13),
        ),
      );
      expect(utf8.decode(await backend.read('Photos/IMG_1.JPG')), 'newer');
      await backend.delete('Photos/IMG_1.JPG');
      await expectLater(
        backend.read('Photos/IMG_1.JPG'),
        throwsA(isA<ObjectNotFoundError>()),
      );
      await backend.dispose();
    },
  );
  for (final folds in [true, false]) {
    final volume = folds ? 'folding' : 'case-exact';
    for (final (arrange, what) in [
      (_writeOldStore, 'the 1.0.0 store'),
      (_writeMerged, 'a folder made again'),
    ]) {
      test('$what on a $volume disk: each plain name refused alone leaves every '
          'key readable, a write refused, a delete working, and the next open '
          'marking', () async {
        final probe = VolatileFileSystem(
          foldsCase: folds,
          windowsStyle: _windows,
        );
        final old = await arrange(probe);
        final modified = {
          for (final object in old)
            object.key: (await probe.statFile(object.path))!.modified,
        };
        final plain = await _plainPaths(probe);
        expect(plain, isNotEmpty);
        for (final path in plain) {
          final disk = VolatileFileSystem(
            foldsCase: folds,
            windowsStyle: _windows,
          );
          await arrange(disk);
          final refusal = FileSystemException(
            'Permission denied',
            path,
            const OSError('Permission denied', 13),
          );
          disk.refuseRename(path, refusal);
          final backend = fileSystemBackendWithSeams(_rootArg, os: disk);
          final deleted = <String>{};
          final written = <String>{};
          final at = 'with $path refused';
          Future<void> check(FileSystemBackend on, String when) => _expectKeys(
            on,
            old,
            modified,
            deleted: deleted,
            written: written,
            at: '$when, $at',
          );
          await check(backend, 'after the open');
          await _noMarkWhilePlain(disk, at);
          // A write fails on the refusal only when the rung tried the name and
          // could not move it: the names still plain after the open say which.
          final stuck = (await FileSystemNamesRung(
            os: SpecCheckedFileSystemOs(disk, base: _root),
            folder: _root,
            durability: Durability.relaxed,
          ).keptNames()).containsValue(path);
          final affected = [
            for (final object in old)
              if (stuck &&
                  (object.path == path || object.path.startsWith('$path/')))
                object,
          ];
          if (affected.isNotEmpty) {
            final object = affected.first;
            await expectLater(
              backend.write(object.key, _bytes('new')),
              throwsA(
                predicate(
                  (error) => '$error'.contains('Permission denied'),
                  'a failure that names the refused rename',
                ),
              ),
              reason: 'a write of ${object.key}, $at',
            );
            await check(backend, 'after the write refused');
            await _noMarkWhilePlain(disk, at);
            await backend.delete(object.key);
            deleted.add(object.key);
            await expectLater(
              backend.read(object.key),
              throwsA(isA<ObjectNotFoundError>()),
              reason: 'a deleted ${object.key}, $at',
            );
          }
          disk.allowRename(path);
          await backend.write('after-refusal', _bytes('later'));
          written.add('after-refusal');
          expect(await backend.read('after-refusal'), _bytes('later'));
          await backend.dispose();
          // A store with a plain name left is renamed and marked by the next
          // open; one whose refused name was deleted has nothing to rename, and
          // changes no byte on open, as the rest of the suite holds.
          final plainLeft = await _plainNames(disk) > 0;
          final next = fileSystemBackendWithSeams(_rootArg, os: disk);
          await check(next, 'after the next open');
          expect(await _plainNames(disk), 0, reason: 'a plain name, $at');
          if (plainLeft) {
            expect(
              await disk.fileExists(_markPath),
              isTrue,
              reason: 'no mark, $at',
            );
          }
          await next.dispose();
        }
      });
    }
  }
}

/// A read-only volume: the store opens, every key reads and lists, no mark
/// lands, and no write lands, on either open.
void _registerReadOnlyOpen() {
  for (final folds in [true, false]) {
    final volume = folds ? 'folding' : 'case-exact';
    test(
      'a 1.0.0 store on a read-only $volume disk opens twice: every key reads, '
      'no mark lands, and no write does',
      () async {
        final disk = VolatileFileSystem(
          foldsCase: folds,
          windowsStyle: _windows,
        );
        final old = await _writeOldStore(disk);
        final modified = {
          for (final object in old)
            object.key: (await disk.statFile(object.path))!.modified,
        };
        disk.settle();
        final before = await _contents(disk, _root);
        disk.readOnly = true;
        for (var open = 1; open <= 2; open++) {
          final backend = fileSystemBackendWithSeams(_rootArg, os: disk);
          await _expectKeys(
            backend,
            old,
            modified,
            deleted: const {},
            written: const {},
            at: 'read-only open $open',
          );
          await expectLater(
            backend.write('fresh', _bytes('x')),
            throwsA(anything),
            reason: 'a write on a read-only volume, open $open',
          );
          await backend.dispose();
        }
        expect(await disk.fileExists(_markPath), isFalse);
        expect(await _contents(disk, _root), before);
      },
    );
  }
}
