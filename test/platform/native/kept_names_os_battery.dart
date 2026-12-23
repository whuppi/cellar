// vm-only: the port's test disk is the in-memory fake, which implements the
// port file that imports dart:io.
import 'dart:convert';
import 'dart:io' show FileSystemException, OSError, PathNotFoundException;
import 'dart:typed_data';

import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/kept_names_os.dart';
import 'package:cellar/src/core/durability.dart';
import 'package:test/test.dart';

import '../../harness/volatile_file_system.dart';

/// The failure set of the battery's store, the map the walk after the rung
/// would hand over: canonical full path to actual full path.
const Map<String, String> _kept = {
  '/b/a!a': '/b/aA',
  '/b/b!b': '/b/bB',
  '/b/b!b.meta.json': '/b/bB.meta.json',
  '/b/!outer': '/b/Outer',
  '/b/!outer/!inner': '/b/Outer/Inner',
  '/b/!outer/!inner/a!a': '/b/Outer/Inner/aA',
  '/b/!outer/y1': '/b/Outer/y1',
  '/b/!merge/two': '/b/Merge/two',
};

Uint8List _b(String text) => Uint8List.fromList(utf8.encode(text));

String _s(Uint8List bytes) => utf8.decode(bytes);

FileSystemException _refused(String path) => FileSystemException(
  'Permission denied',
  path,
  const OSError('Permission denied', 13),
);

/// A fake that records every port call it receives, with its arguments, and
/// otherwise behaves as the fake does. The empty port must leave the same
/// record behind as a direct call.
final class _Recorder extends VolatileFileSystem {
  final List<String> log = [];

  @override
  String systemPath(String path) {
    log.add('systemPath($path)');
    return super.systemPath(path);
  }

  @override
  Future<void> deleteFile(String path) {
    log.add('deleteFile($path)');
    return super.deleteFile(path);
  }

  @override
  Future<void> renameOver(String fromPath, String toPath) {
    log.add('renameOver($fromPath, $toPath)');
    return super.renameOver(fromPath, toPath);
  }

  @override
  Future<void> renameFolder(String fromPath, String toPath) {
    log.add('renameFolder($fromPath, $toPath)');
    return super.renameFolder(fromPath, toPath);
  }

  @override
  bool isFolderInUse(FileSystemException error) {
    log.add('isFolderInUse(${error.message})');
    return super.isFolderInUse(error);
  }

  @override
  bool isCrossDevice(FileSystemException error) {
    log.add('isCrossDevice(${error.message})');
    return super.isCrossDevice(error);
  }

  @override
  Future<bool> sameFile(String pathA, String pathB) {
    log.add('sameFile($pathA, $pathB)');
    return super.sameFile(pathA, pathB);
  }

  @override
  Future<void> sweepTombstones(String baseDir) {
    log.add('sweepTombstones($baseDir)');
    return super.sweepTombstones(baseDir);
  }

  @override
  Future<bool> excludeFromBackup(String directoryPath) {
    log.add('excludeFromBackup($directoryPath)');
    return super.excludeFromBackup(directoryPath);
  }

  @override
  Future<void> takeOverBackupExclusion(String directoryPath) {
    log.add('takeOverBackupExclusion($directoryPath)');
    return super.takeOverBackupExclusion(directoryPath);
  }

  @override
  Future<void> removeOwnExclusion(String directoryPath) {
    log.add('removeOwnExclusion($directoryPath)');
    return super.removeOwnExclusion(directoryPath);
  }

  @override
  Future<List<String>> createFolder(String path) {
    log.add('createFolder($path)');
    return super.createFolder(path);
  }

  @override
  Future<bool> fileExists(String path) {
    log.add('fileExists($path)');
    return super.fileExists(path);
  }

  @override
  Future<bool> folderExists(String path) {
    log.add('folderExists($path)');
    return super.folderExists(path);
  }

  @override
  Future<FileFacts?> statFile(String path) {
    log.add('statFile($path)');
    return super.statFile(path);
  }

  @override
  Future<DateTime?> statFolder(String path) {
    log.add('statFolder($path)');
    return super.statFolder(path);
  }

  @override
  Future<Uint8List> readFile(String path) {
    log.add('readFile($path)');
    return super.readFile(path);
  }

  @override
  Future<Uint8List> readFilePrefix(String path, {required int max}) {
    log.add('readFilePrefix($path, $max)');
    return super.readFilePrefix(path, max: max);
  }

  @override
  Stream<List<int>> openRead(String path) {
    log.add('openRead($path)');
    return super.openRead(path);
  }

  @override
  Future<Uint8List> readFileRange(
    String path, {
    required int start,
    required int length,
  }) {
    log.add('readFileRange($path, $start, $length)');
    return super.readFileRange(path, start: start, length: length);
  }

  @override
  Future<void> writeFile(String path, Uint8List bytes) {
    log.add('writeFile($path, ${_s(bytes)})');
    return super.writeFile(path, bytes);
  }

  @override
  Future<FileWriter> openWrite(String path) {
    log.add('openWrite($path)');
    return super.openWrite(path);
  }

  @override
  Future<void> copyFile(String fromPath, String toPath) {
    log.add('copyFile($fromPath, $toPath)');
    return super.copyFile(fromPath, toPath);
  }

  @override
  Stream<FolderEntry> listFolder(String path, {required bool recursive}) {
    log.add('listFolder($path, $recursive)');
    return super.listFolder(path, recursive: recursive);
  }

  @override
  Future<void> deleteFolder(String path, {required bool recursive}) {
    log.add('deleteFolder($path, $recursive)');
    return super.deleteFolder(path, recursive: recursive);
  }

  @override
  Future<String> createTempFolder(String prefix) {
    log.add('createTempFolder($prefix)');
    return super.createTempFolder(prefix);
  }

  @override
  Future<void> flush({
    required List<String> files,
    required List<String> folders,
    required Durability level,
  }) {
    log.add('flush($files, $folders, $level)');
    return super.flush(files: files, folders: folders, level: level);
  }

  @override
  Future<void> hardLink(String existingPath, String linkPath) {
    log.add('hardLink($existingPath, $linkPath)');
    return super.hardLink(existingPath, linkPath);
  }

  @override
  Future<HeldFile?> holdOpen(String path) {
    log.add('holdOpen($path)');
    return super.holdOpen(path);
  }

  @override
  bool isStoreFull(FileSystemException error) {
    log.add('isStoreFull(${error.message})');
    return super.isStoreFull(error);
  }

  @override
  bool isFlushRefusal(FileSystemException error) {
    log.add('isFlushRefusal(${error.message})');
    return super.isFlushRefusal(error);
  }

  @override
  Future<void> overwriteFile(String path, Uint8List bytes) {
    log.add('overwriteFile($path, ${_s(bytes)})');
    return super.overwriteFile(path, bytes);
  }

  @override
  Future<StoreLock> lockFile(
    String path, {
    Duration wait = storeLockWait,
    bool shared = false,
  }) {
    log.add('lockFile($path)');
    return super.lockFile(path, wait: wait, shared: shared);
  }

  @override
  bool get lockSupported {
    log.add('lockSupported');
    return super.lockSupported;
  }

  @override
  bool get cacheRootIsCleanedFileByFile {
    log.add('cacheRootIsCleanedFileByFile');
    return super.cacheRootIsCleanedFileByFile;
  }

  @override
  Future<void> setModified(String path, DateTime time) {
    log.add('setModified($path, $time)');
    return super.setModified(path, time);
  }

  @override
  DateTime now() {
    log.add('now');
    return super.now();
  }

  @override
  Duration monotonic() {
    log.add('monotonic');
    return super.monotonic();
  }
}

/// The store the battery opens: `/b` holds every kind of kept name, and on the
/// exact volume also the lower-case `aa` that the folding volume cannot hold.
Future<VolatileFileSystem> _store({required bool folds}) =>
    _fill(VolatileFileSystem(foldsCase: folds), folds: folds);

/// Writes the battery's store onto [disk].
Future<VolatileFileSystem> _fill(
  VolatileFileSystem disk, {
  required bool folds,
}) async {
  await disk.createFolder('/b');
  await disk.createFolder('/b/Outer/Inner');
  await disk.createFolder('/b/!merge');
  await disk.createFolder('/b/Merge');
  Future<void> put(String path, String text) => disk.writeFile(path, _b(text));
  await put('/b/aA', 'kept-bytes');
  await put('/b/bB', 'pair-body');
  await put('/b/bB.meta.json', 'pair-meta');
  await put('/b/Outer/x', 'x-bytes');
  await put('/b/Outer/y1', 'y1-bytes');
  await put('/b/Outer/Inner/aA', 'deep-bytes');
  await put('/b/plain.txt', 'plain-bytes');
  await put('/b/!merge/one', 'one-bytes');
  await put('/b/Merge/two', 'two-bytes');
  if (!folds) await put('/b/aa', 'lower-bytes');
  return disk;
}

/// The port over [disk] with the battery's failure set.
KeptNamesOs _port(FileSystemOs disk) =>
    KeptNamesOs(disk, durability: Durability.strict)..keep(_kept);

/// The flush calls a recording fake made, in order.
List<String> _flushes(_Recorder disk) => [
  for (final line in disk.log)
    if (line.startsWith('flush(')) line,
];

/// The paths of a folder's listing, sorted.
Future<List<String>> _names(FileSystemOs os, String folder) async {
  final listed = await os.listFolder(folder, recursive: false).toList();
  return [for (final entry in listed) entry.path]..sort();
}

/// Every member of the port, in a fixed order, on a fresh folder `/s`. Returns
/// what each answer was, so two runs can be compared.
Future<List<String>> _everyMember(FileSystemOs os) async {
  final out = <String>[];
  Future<void> put(String path, String text) => os.writeFile(path, _b(text));
  out.add(os.systemPath('/s'));
  await os.createFolder('/s/d');
  await put('/s/d/a', 'one');
  await put('/s/d/b', 'two');
  await os.copyFile('/s/d/a', '/s/d/c');
  await os.hardLink('/s/d/a', '/s/d/h');
  final writer = await os.openWrite('/s/d/w');
  writer.add([1, 2]);
  await writer.close();
  await os.overwriteFile('/s/d/c', _b('X'));
  await os.setModified('/s/d/c', DateTime.utc(2001));
  await os.renameOver('/s/d/b', '/s/d/b2');
  await os.renameFolder('/s/d', '/s/e');
  await os.createFolder('/s/e/sub');
  await os.deleteFile('/s/e/h');
  await os.deleteFolder('/s/e/sub', recursive: false);
  out.add('${await os.sameFile('/s/e/a', '/s/e/c')}');
  out.add('${await os.fileExists('/s/e/a')} ${await os.folderExists('/s/e')}');
  out.add('${(await os.statFile('/s/e/a'))?.size}');
  out.add('${await os.statFolder('/s/e') != null}');
  out.add(_s(await os.readFile('/s/e/a')));
  out.add(_s(await os.readFilePrefix('/s/e/a', max: 2)));
  out.add(_s(await os.readFileRange('/s/e/a', start: 1, length: 1)));
  final streamed = await os.openRead('/s/e/a').expand((c) => c).toList();
  out.add(_s(Uint8List.fromList(streamed)));
  out.add('${await os.holdOpen('/s/e/a') == null}');
  out.add((await _names(os, '/s/e')).join(','));
  await os.flush(
    files: const ['/s/e/a'],
    folders: const ['/s/e'],
    level: Durability.strict,
  );
  await os.sweepTombstones('/s');
  out.add('${await os.excludeFromBackup('/s/e')}');
  await os.takeOverBackupExclusion('/s/e');
  await os.removeOwnExclusion('/s/e');
  await os.createTempFolder('probe');
  final lock = await os.lockFile('/s/lock');
  await lock.release();
  final failure = FileSystemException('x', '/s');
  out.add('${os.isStoreFull(failure)} ${os.isFolderInUse(failure)}');
  out.add('${os.isCrossDevice(failure)} ${os.isFlushRefusal(failure)}');
  out.add('${os.lockSupported} ${os.cacheRootIsCleanedFileByFile}');
  out.add('${os.now().millisecondsSinceEpoch}');
  return out;
}

void _both(String name, Future<void> Function(bool folds) body) {
  test('$name (exact volume)', () => body(false));
  test('$name (folding volume)', () => body(true));
}

void _exactOnly(
  String name,
  Future<void> Function(VolatileFileSystem disk) body,
) {
  test('$name (exact volume)', () async => body(await _store(folds: false)));
}

void registerKeptNamesOsTests() {
  group('a kept name reads under its canonical spelling', () {
    _both('a kept file reads its bytes, and its actual file stays put', (
      folds,
    ) async {
      final disk = await _store(folds: folds);
      final os = _port(disk);
      expect(_s(await os.readFile('/b/a!a')), 'kept-bytes');
      expect(disk.exists('/b/aA'), isTrue);
    });

    _both('a name below a kept folder reads through the folder', (folds) async {
      final os = _port(await _store(folds: folds));
      expect(_s(await os.readFile('/b/!outer/x')), 'x-bytes');
      expect(_s(await os.readFile('/b/!outer/y1')), 'y1-bytes');
      expect(_s(await os.readFile('/b/!outer/!inner/a!a')), 'deep-bytes');
    });

    _both('a name of a merge that did not finish reads in both folders', (
      folds,
    ) async {
      final os = _port(await _store(folds: folds));
      expect(_s(await os.readFile('/b/!merge/one')), 'one-bytes');
      expect(_s(await os.readFile('/b/!merge/two')), 'two-bytes');
    });

    _both('a plain name reads as it is', (folds) async {
      final os = _port(await _store(folds: folds));
      expect(_s(await os.readFile('/b/plain.txt')), 'plain-bytes');
    });

    _both('every reader answers for a kept file', (folds) async {
      final os = _port(await _store(folds: folds));
      expect(await os.fileExists('/b/a!a'), isTrue);
      expect(await os.folderExists('/b/a!a'), isFalse);
      expect((await os.statFile('/b/a!a'))?.size, 10);
      expect(await os.statFolder('/b/!outer'), isNotNull);
      expect(_s(await os.readFilePrefix('/b/a!a', max: 4)), 'kept');
      expect(_s(await os.readFileRange('/b/a!a', start: 5, length: 3)), 'byt');
      final streamed = await os.openRead('/b/a!a').expand((c) => c).toList();
      expect(_s(Uint8List.fromList(streamed)), 'kept-bytes');
    });

    _exactOnly('a guard name the folder holds as spelled reads its own file', (
      disk,
    ) async {
      expect(_s(await _port(disk).readFile('/b/aa')), 'lower-bytes');
    });

    _both('a guard name the folder does not hold answers absent', (
      folds,
    ) async {
      final disk = await _store(folds: folds);
      if (!folds) await disk.deleteFile('/b/aa');
      final os = _port(disk);
      expect(await os.fileExists('/b/aa'), isFalse);
      expect(await os.folderExists('/b/aa'), isFalse);
      expect(await os.statFile('/b/aa'), isNull);
      expect(await os.statFolder('/b/aa'), isNull);
      await expectLater(
        os.readFile('/b/aa'),
        throwsA(isA<PathNotFoundException>()),
      );
      await expectLater(
        os.listFolder('/b/aa', recursive: false).toList(),
        throwsA(isA<PathNotFoundException>()),
      );
      expect(_s(await os.readFile('/b/a!a')), 'kept-bytes');
      expect(disk.exists('/b/aA'), isTrue);
    });
  });

  group('listing gives the canonical names, each once', () {
    _both('the store root lists its names as the format spells them', (
      folds,
    ) async {
      final os = _port(await _store(folds: folds));
      expect(
        await _names(os, '/b'),
        [
          '/b/!merge',
          '/b/!outer',
          '/b/Merge',
          '/b/a!a',
          '/b/b!b',
          '/b/b!b.meta.json',
          '/b/plain.txt',
          if (!folds) '/b/aa',
        ]..sort(),
      );
    });

    _both('a kept folder lists its names below it', (folds) async {
      final os = _port(await _store(folds: folds));
      expect(await _names(os, '/b/!outer'), [
        '/b/!outer/!inner',
        '/b/!outer/x',
        '/b/!outer/y1',
      ]);
    });

    _both('a recursive listing reaches every name below a kept folder', (
      folds,
    ) async {
      final os = _port(await _store(folds: folds));
      final listed = await os
          .listFolder('/b/!outer', recursive: true)
          .map((entry) => entry.path)
          .toList();
      expect(listed.toSet(), {
        '/b/!outer/!inner',
        '/b/!outer/!inner/a!a',
        '/b/!outer/x',
        '/b/!outer/y1',
      });
      expect(listed.length, 4);
    });

    _both(
      'a merge that did not finish lists each name once, from both folders',
      (folds) async {
        final os = _port(await _store(folds: folds));
        expect(await _names(os, '/b/!merge'), [
          '/b/!merge/one',
          '/b/!merge/two',
        ]);
      },
    );
  });

  group('a create settles the names it covers before it writes', () {
    _both('a write to a kept file renames it first', (folds) async {
      final disk = await _store(folds: folds);
      final os = _port(disk);
      await os.writeFile('/b/a!a', _b('new'));
      expect(_s(await os.readFile('/b/a!a')), 'new');
      expect(disk.exists('/b/aA'), isFalse);
      expect(disk.exists('/b/a!a'), isTrue);
    });

    _both('a write below a kept folder renames the folder first', (
      folds,
    ) async {
      final disk = await _store(folds: folds);
      final os = _port(disk);
      await os.writeFile('/b/!outer/z', _b('z'));
      expect(disk.exists('/b/Outer'), isFalse);
      expect(_s(await os.readFile('/b/!outer/z')), 'z');
      expect(_s(await os.readFile('/b/!outer/x')), 'x-bytes');
      expect(_s(await os.readFile('/b/!outer/y1')), 'y1-bytes');
      expect(_s(await os.readFile('/b/!outer/!inner/a!a')), 'deep-bytes');
    });

    _both('a write in a nested kept folder renames both folders first', (
      folds,
    ) async {
      final disk = await _store(folds: folds);
      final os = _port(disk);
      await os.writeFile('/b/!outer/!inner/new', _b('n'));
      expect(_s(await os.readFile('/b/!outer/!inner/new')), 'n');
      expect(_s(await os.readFile('/b/!outer/!inner/a!a')), 'deep-bytes');
      expect(_s(await os.readFile('/b/!outer/x')), 'x-bytes');
      expect(disk.exists('/b/Outer'), isFalse);
    });

    _both('a write at a guard name renames the shadowed entry first', (
      folds,
    ) async {
      final disk = await _store(folds: folds);
      if (!folds) await disk.deleteFile('/b/aa');
      final os = _port(disk);
      await os.writeFile('/b/aa', _b('w'));
      expect(_s(await os.readFile('/b/a!a')), 'kept-bytes');
      expect(_s(await os.readFile('/b/aa')), 'w');
    });

    _both('a guard write whose rename is refused writes nothing', (
      folds,
    ) async {
      final disk = await _store(folds: folds);
      if (!folds) await disk.deleteFile('/b/aa');
      final os = _port(disk);
      final refusal = _refused('/b/aA');
      disk.refuseRename('/b/aA', refusal);
      await expectLater(os.writeFile('/b/aa', _b('w')), throwsA(same(refusal)));
      expect(await os.fileExists('/b/aa'), isFalse);
      expect(_s(await os.readFile('/b/a!a')), 'kept-bytes');
      disk.allowRename('/b/aA');
      await os.writeFile('/b/aa', _b('w'));
      expect(_s(await os.readFile('/b/aa')), 'w');
    });

    _both('a copy into a kept folder renames the folder first', (folds) async {
      final disk = await _store(folds: folds);
      final os = _port(disk);
      await os.copyFile('/b/plain.txt', '/b/!outer/copied');
      expect(disk.exists('/b/Outer'), isFalse);
      expect(_s(await os.readFile('/b/!outer/copied')), 'plain-bytes');
    });

    _both('a copy out of a kept folder reads the kept file', (folds) async {
      final os = _port(await _store(folds: folds));
      await os.copyFile('/b/!outer/x', '/b/copy2');
      expect(_s(await os.readFile('/b/copy2')), 'x-bytes');
    });

    _both('a hard link into a kept folder renames the folder first', (
      folds,
    ) async {
      final os = _port(await _store(folds: folds));
      await os.hardLink('/b/!outer/x', '/b/!outer/hl');
      expect(_s(await os.readFile('/b/!outer/hl')), 'x-bytes');
    });

    _both('an open write into a kept folder writes the file', (folds) async {
      final os = _port(await _store(folds: folds));
      final writer = await os.openWrite('/b/!outer/w');
      writer.add(utf8.encode('ww'));
      await writer.close();
      expect(_s(await os.readFile('/b/!outer/w')), 'ww');
    });

    _both('an overwrite of a kept file keeps the tail of its bytes', (
      folds,
    ) async {
      final os = _port(await _store(folds: folds));
      await os.overwriteFile('/b/a!a', _b('XX'));
      expect(_s(await os.readFile('/b/a!a')), 'XXpt-bytes');
    });

    _both('a folder made in a kept folder is made under the canonical name', (
      folds,
    ) async {
      final disk = await _store(folds: folds);
      final os = _port(disk);
      await os.createFolder('/b/!outer/dir');
      expect(await os.folderExists('/b/!outer/dir'), isTrue);
      expect(disk.exists('/b/Outer'), isFalse);
    });

    _both('a time set on a kept file lands on it', (folds) async {
      final os = _port(await _store(folds: folds));
      final when = DateTime.utc(2001);
      await os.setModified('/b/a!a', when);
      expect((await os.statFile('/b/a!a'))?.modified, when);
    });

    _both('a lock on a guard name renames the shadowed entry first', (
      folds,
    ) async {
      final disk = await _store(folds: folds);
      if (!folds) await disk.deleteFile('/b/aa');
      final os = _port(disk);
      final lock = await os.lockFile('/b/aa');
      await lock.release();
      expect(_s(await os.readFile('/b/a!a')), 'kept-bytes');
    });
  });

  group('the rest of the port', () {
    _both('a lock on a kept file renames it first', (folds) async {
      final disk = await _store(folds: folds);
      final os = _port(disk);
      final lock = await os.lockFile('/b/a!a');
      await lock.release();
      expect(disk.exists('/b/aA'), isFalse);
      expect(_s(await os.readFile('/b/a!a')), 'kept-bytes');
    });

    _both('a rename onto a guard name renames the shadowed entry first', (
      folds,
    ) async {
      final disk = await _store(folds: folds);
      if (!folds) await disk.deleteFile('/b/aa');
      final os = _port(disk);
      await os.renameOver('/b/plain.txt', '/b/aa');
      expect(_s(await os.readFile('/b/a!a')), 'kept-bytes');
      expect(_s(await os.readFile('/b/aa')), 'plain-bytes');
      expect(await os.fileExists('/b/plain.txt'), isFalse);
    });

    _both('calls on the base folder pass through under kept names', (
      folds,
    ) async {
      final os = _port(await _store(folds: folds));
      await os.sweepTombstones('/b');
      await os.takeOverBackupExclusion('/b');
      expect(await os.excludeFromBackup('/b'), isA<bool>());
      await os.removeOwnExclusion('/b');
      expect(await os.createTempFolder('probe'), isNotEmpty);
      expect(_s(await os.readFile('/b/a!a')), 'kept-bytes');
    });
  });

  group('a delete or a move takes the entry it covers with it', () {
    _both('a delete of a kept file removes its actual file', (folds) async {
      final disk = await _store(folds: folds);
      final os = _port(disk);
      await os.deleteFile('/b/a!a');
      expect(await os.fileExists('/b/a!a'), isFalse);
      expect(disk.exists('/b/aA'), isFalse);
    });

    _both('a delete at a guard name leaves the shadowed file alone', (
      folds,
    ) async {
      final disk = await _store(folds: folds);
      final os = _port(disk);
      await os.deleteFile('/b/aa');
      expect(_s(await os.readFile('/b/a!a')), 'kept-bytes');
      if (!folds) expect(await os.fileExists('/b/aa'), isFalse);
    });

    _both('a delete below a kept folder removes the file', (folds) async {
      final os = _port(await _store(folds: folds));
      await os.deleteFile('/b/!outer/x');
      expect(await os.fileExists('/b/!outer/x'), isFalse);
      expect(_s(await os.readFile('/b/!outer/y1')), 'y1-bytes');
    });

    _both('a recursive delete of a kept folder drops every entry below it', (
      folds,
    ) async {
      final disk = await _store(folds: folds);
      final os = _port(disk);
      await os.deleteFolder('/b/!outer', recursive: true);
      expect(await os.folderExists('/b/!outer'), isFalse);
      expect(await os.fileExists('/b/!outer/!inner/a!a'), isFalse);
      expect(disk.exists('/b/Outer'), isFalse);
      expect(_s(await os.readFile('/b/a!a')), 'kept-bytes');
    });

    _both('a rename away of a kept file moves its actual file', (folds) async {
      final os = _port(await _store(folds: folds));
      await os.renameOver('/b/a!a', '/b/moved');
      expect(_s(await os.readFile('/b/moved')), 'kept-bytes');
      expect(await os.fileExists('/b/a!a'), isFalse);
    });

    _both('a rename away of a kept folder moves it and its entries with it', (
      folds,
    ) async {
      final os = _port(await _store(folds: folds));
      await os.renameFolder('/b/!outer', '/b/moved-outer');
      expect(_s(await os.readFile('/b/moved-outer/x')), 'x-bytes');
      expect(_s(await os.readFile('/b/moved-outer/Inner/aA')), 'deep-bytes');
      expect(await os.fileExists('/b/!outer/x'), isFalse);
      expect(await os.fileExists('/b/!outer/!inner/a!a'), isFalse);
    });

    _both('a rename away of a guard name is a missing file', (folds) async {
      final disk = await _store(folds: folds);
      if (!folds) await disk.deleteFile('/b/aa');
      final os = _port(disk);
      await expectLater(
        os.renameOver('/b/aa', '/b/z'),
        throwsA(isA<PathNotFoundException>()),
      );
      expect(_s(await os.readFile('/b/a!a')), 'kept-bytes');
    });
  });

  group('a flush names the folders the entries are in', () {
    test('a flush of a kept folder names its actual folder', () async {
      final disk = _Recorder();
      await _fill(disk, folds: false);
      disk.log.clear();
      await _port(disk).flush(
        files: const [],
        folders: const ['/b/!outer'],
        level: Durability.strict,
      );
      expect(_flushes(disk), ['flush([], [/b/Outer], Durability.strict)']);
    });

    test('a flush of a merge that did not finish names both folders', () async {
      final disk = _Recorder();
      await _fill(disk, folds: false);
      disk.log.clear();
      await _port(disk).flush(
        files: const [],
        folders: const ['/b/!merge'],
        level: Durability.strict,
      );
      expect(_flushes(disk), [
        'flush([], [/b/!merge, /b/Merge], Durability.strict)',
      ]);
    });

    _both('a flush of a missing path throws, as the fake does', (folds) async {
      final os = _port(await _store(folds: folds));
      await expectLater(
        os.flush(
          files: const [],
          folders: const ['/b/nothing'],
          level: Durability.strict,
        ),
        throwsA(isA<FileSystemException>()),
      );
    });

    _both('a flush of a guard name is a missing file', (folds) async {
      final disk = await _store(folds: folds);
      if (!folds) await disk.deleteFile('/b/aa');
      await expectLater(
        _port(disk).flush(
          files: const [],
          folders: const ['/b/aa'],
          level: Durability.strict,
        ),
        throwsA(isA<PathNotFoundException>()),
      );
    });
  });

  group('the path of a handle names the actual file', () {
    _both('systemPath maps a kept name and leaves a guard name alone', (
      folds,
    ) async {
      final os = _port(await _store(folds: folds));
      expect(os.systemPath('/b/!outer/x'), '/b/Outer/x');
      expect(os.systemPath('/b/a!a'), '/b/aA');
      expect(os.systemPath('/b/aa'), '/b/aa');
    });

    _both('sameFile compares the actual files of two kept names', (
      folds,
    ) async {
      final os = _port(await _store(folds: folds));
      expect(await os.sameFile('/b/a!a', '/b/!outer/y1'), isFalse);
      expect(await os.sameFile('/b/a!a', '/b/a!a'), isTrue);
    });

    _both('sameFile and holdOpen name a guard name as a missing file', (
      folds,
    ) async {
      final disk = await _store(folds: folds);
      if (!folds) await disk.deleteFile('/b/aa');
      final os = _port(disk);
      await expectLater(
        os.sameFile('/b/aa', '/b/a!a'),
        throwsA(isA<PathNotFoundException>()),
      );
      await expectLater(
        os.holdOpen('/b/aa'),
        throwsA(isA<PathNotFoundException>()),
      );
    });
  });

  group('a pair moves together, the body first', () {
    test(
      'the folder is flushed between the body rename and the sidecar rename',
      () async {
        final disk = _Recorder();
        await _fill(disk, folds: false);
        final os = _port(disk);
        disk.log.clear();
        await os.writeFile('/b/b!b.meta.json', _b('new-meta'));
        final order = [
          for (final line in disk.log)
            if (line.startsWith('renameOver(') || line.startsWith('flush('))
              line,
        ];
        expect(order, [
          'renameOver(/b/bB, /b/b!b)',
          'flush([], [/b], Durability.strict)',
          'renameOver(/b/bB.meta.json, /b/b!b.meta.json)',
        ]);
      },
    );

    _both('a body whose rename is refused leaves the pair as it was', (
      folds,
    ) async {
      final disk = await _store(folds: folds);
      final os = _port(disk);
      final refusal = _refused('/b/bB');
      disk.refuseRename('/b/bB', refusal);
      await expectLater(
        os.writeFile('/b/b!b.meta.json', _b('new-meta')),
        throwsA(same(refusal)),
      );
      expect(_s(await os.readFile('/b/b!b')), 'pair-body');
      expect(_s(await os.readFile('/b/b!b.meta.json')), 'pair-meta');
      expect(disk.exists('/b/b!b'), isFalse);
      expect(disk.exists('/b/bB.meta.json'), isTrue);
      disk.allowRename('/b/bB');
      await os.writeFile('/b/b!b.meta.json', _b('new-meta'));
      expect(_s(await os.readFile('/b/b!b.meta.json')), 'new-meta');
      expect(_s(await os.readFile('/b/b!b')), 'pair-body');
    });

    _both('a sidecar whose rename is refused after its body keeps the body', (
      folds,
    ) async {
      final disk = await _store(folds: folds);
      final os = _port(disk);
      final refusal = _refused('/b/bB.meta.json');
      disk.refuseRename('/b/bB.meta.json', refusal);
      await expectLater(
        os.writeFile('/b/b!b.meta.json', _b('new-meta')),
        throwsA(same(refusal)),
      );
      expect(disk.exists('/b/b!b'), isTrue);
      expect(disk.exists('/b/bB'), isFalse);
      expect(_s(await os.readFile('/b/b!b')), 'pair-body');
      expect(_s(await os.readFile('/b/b!b.meta.json')), 'pair-meta');
      disk.allowRename('/b/bB.meta.json');
      await os.writeFile('/b/b!b.meta.json', _b('new-meta'));
      expect(_s(await os.readFile('/b/b!b.meta.json')), 'new-meta');
    });

    _both(
      'a body written while its sidecar is refused renames the body first',
      (folds) async {
        final disk = await _store(folds: folds);
        final os = _port(disk);
        final refusal = _refused('/b/bB.meta.json');
        disk.refuseRename('/b/bB.meta.json', refusal);
        await expectLater(
          os.writeFile('/b/b!b', _b('new-body')),
          throwsA(same(refusal)),
        );
        expect(disk.exists('/b/b!b'), isTrue);
        expect(_s(await os.readFile('/b/b!b')), 'pair-body');
      },
    );
  });

  group('two instances', () {
    _both(
      'a store another instance finished is followed, and this one writes on',
      (folds) async {
        final disk = await _store(folds: folds);
        final os = _port(disk);
        // The other instance's rung, run to its end: every name at its canonical
        // spelling, the merged folder gone.
        await disk.renameOver('/b/aA', '/b/a!a');
        await disk.renameOver('/b/bB', '/b/b!b');
        await disk.renameOver('/b/bB.meta.json', '/b/b!b.meta.json');
        await disk.renameFolder('/b/Outer', '/b/!outer');
        await disk.renameFolder('/b/!outer/Inner', '/b/!outer/!inner');
        await disk.renameOver('/b/!outer/!inner/aA', '/b/!outer/!inner/a!a');
        await disk.renameOver('/b/Merge/two', '/b/!merge/two');
        await disk.deleteFolder('/b/Merge', recursive: false);
        expect(_s(await os.readFile('/b/a!a')), 'kept-bytes');
        expect(_s(await os.readFile('/b/b!b')), 'pair-body');
        expect(_s(await os.readFile('/b/b!b.meta.json')), 'pair-meta');
        expect(_s(await os.readFile('/b/!outer/x')), 'x-bytes');
        expect(_s(await os.readFile('/b/!outer/y1')), 'y1-bytes');
        expect(_s(await os.readFile('/b/!outer/!inner/a!a')), 'deep-bytes');
        expect(_s(await os.readFile('/b/!merge/two')), 'two-bytes');
        await os.writeFile('/b/a!a', _b('again'));
        expect(_s(await os.readFile('/b/a!a')), 'again');
        expect(disk.exists('/b/aA'), isFalse);
      },
    );
  });

  group('an entry another instance renamed stays renamed', () {
    _both(
      'a new file at the old actual name is not answered for the renamed one',
      (folds) async {
        final disk = await _store(folds: folds);
        final os = _port(disk);
        await disk.renameOver('/b/aA', '/b/a!a');
        expect(_s(await os.readFile('/b/a!a')), 'kept-bytes');
        await disk.writeFile('/b/aA', _b('intruder'));
        expect(_s(await os.readFile('/b/a!a')), 'kept-bytes');
      },
    );
  });

  group('corrections: a handle, a last delete, a folder renamed by another instance', () {
    test('holdOpen answers the descriptor path of the inner port', () async {
      final disk = await _store(folds: false);
      disk.holdsDescriptors = true;
      final held = await _port(disk).holdOpen('/b/a!a');
      expect(held, isNotNull);
      expect(held!.path, startsWith('/dev/fd/'));
    });

    test(
      'the last delete of an unfinished merge flushes the merged folder too',
      () async {
        final disk = _Recorder();
        await _fill(disk, folds: false);
        final os = KeptNamesOs(disk, durability: Durability.strict)
          ..keep({'/b/!merge/two': '/b/Merge/two'});
        await os.deleteFile('/b/!merge/two');
        expect(os.isEmpty, isFalse);
        disk.log.clear();
        await os.flush(
          files: const [],
          folders: const ['/b/!merge'],
          level: Durability.strict,
        );
        expect(_flushes(disk), [
          'flush([], [/b/!merge, /b/Merge], Durability.strict)',
        ]);
      },
    );

    _both(
      'a folder another instance renamed, its files not, still reads and writes',
      (folds) async {
        final disk = await _store(folds: folds);
        final os = _port(disk);
        await disk.renameFolder('/b/Outer', '/b/!outer');
        expect(_s(await os.readFile('/b/!outer/x')), 'x-bytes');
        expect(_s(await os.readFile('/b/!outer/y1')), 'y1-bytes');
        expect(_s(await os.readFile('/b/!outer/!inner/a!a')), 'deep-bytes');
        await os.writeFile('/b/!outer/!inner/new', _b('n'));
        expect(_s(await os.readFile('/b/!outer/!inner/new')), 'n');
        expect(_s(await os.readFile('/b/!outer/!inner/a!a')), 'deep-bytes');
      },
    );

    _both(
      'a name of a merge whose file another instance removed is not listed',
      (folds) async {
        final disk = await _store(folds: folds);
        final os = _port(disk);
        await disk.deleteFile('/b/Merge/two');
        expect(await _names(os, '/b/!merge'), ['/b/!merge/one']);
      },
    );
  });

  group('the empty port', () {
    test('keep drops an entry that names its own path', () {
      final port = KeptNamesOs(
        VolatileFileSystem(),
        durability: Durability.strict,
      )..keep({'/b/x': '/b/x'});
      expect(port.isEmpty, isTrue);
      port.keep(_kept);
      expect(port.isEmpty, isFalse);
    });

    test(
      'reaches the disk with the same arguments and answers as a direct call',
      () async {
        final direct = _Recorder();
        final wrapped = _Recorder();
        final viaPort = KeptNamesOs(wrapped, durability: Durability.strict);
        expect(viaPort.isEmpty, isTrue);
        final answers = await _everyMember(direct);
        expect(await _everyMember(viaPort), answers);
        expect(wrapped.log, direct.log);
        expect(direct.log, isNotEmpty);
      },
    );
  });
}
