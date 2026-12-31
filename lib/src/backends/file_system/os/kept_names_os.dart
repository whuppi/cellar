/// The file-system port over the names an earlier build wrote plain, which the
/// rename rung could not change.
///
/// [KeptNamesOs.keep] takes the failure set: one entry per name still plain,
/// from its canonical full path (the spelling the format gives) to its actual
/// full path (the spelling on the disk). With no entry every call goes straight
/// through. With entries, a path is answered under its canonical spelling, and
/// a create first settles the entries it covers by renaming them to their
/// canonical names. Two rules keep the store whole on a volume that folds case:
///
/// - A guard name: a component that no entry names, but that equals an entry's
///   actual name after lowering. A folding volume would answer it with that
///   entry's file, so it answers absent unless its folder holds it as spelled.
/// - A pair, a body and its sidecar, moves together, the body first. A canonical
///   sidecar beside a plain body is taken by the next rung for an older object's
///   leftover.
///
/// A partial rename by another instance, an ancestor folder moved and the files
/// under it not, is not followed until that instance's next open.
library;

import 'dart:io' show FileSystemException, OSError, PathNotFoundException;
import 'dart:typed_data';

import 'package:cellar/src/backends/file_system/file_system_paths.dart'
    show foldersAbove, nameOf, parentOf;
import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/contract/durability.dart';
import 'package:cellar/src/foundation/crc32.dart';
import 'package:cellar/src/rules/reserved_key_names.dart' show sidecarSuffix;

/// [path] without the `/` that ends a folder's path: the form the entries use.
String _bare(String path) => path.length > 1 && path.endsWith('/')
    ? path.substring(0, path.length - 1)
    : path;

/// What the port reads many times while entries exist, built on first use and
/// dropped on every change of the entries.
final class _Index {
  _Index(Map<String, String> entries) {
    entryKeys.addAll(entries.keys);
    for (final entry in entries.entries) {
      canonicalOf[entry.value] = entry.key;
      shadows
          .putIfAbsent(
            '${parentOf(entry.value)}/${nameOf(entry.value).toLowerCase()}',
            () => [],
          )
          .add(entry.key);
      children.putIfAbsent(parentOf(entry.key), () => []).add(entry.key);
      var child = entry.key;
      for (final parent in foldersAbove(entry.key)) {
        subfolders.putIfAbsent(parent, () => {}).add(child);
        child = parent;
      }
    }
  }

  /// The canonical paths directly below each folder on the way to an entry: a
  /// folder the disk may not hold, a name split over folders that exist only as
  /// entries.
  final Map<String, Set<String>> subfolders = {};

  /// The canonical paths of the entries when this index was built.
  final Set<String> entryKeys = {};

  /// The canonical path of each entry, by its actual path.
  final Map<String, String> canonicalOf = {};

  /// The canonical paths of the entries whose actual name is a folder's name
  /// lowered, by that folder and lowered name: the candidates of a guard.
  final Map<String, List<String>> shadows = {};

  /// The canonical paths of the entries, by the canonical folder above them.
  final Map<String, List<String>> children = {};
}

/// The file-system port over the names an earlier build wrote plain: [keep]
/// gives it the failure set, and it answers for those names under the spelling
/// the format gives. See the library comment for the rules.
final class KeptNamesOs implements FileSystemOs {
  /// A port over the file system `inner` with no kept name. `durability` is the
  /// level the flush of a pair's folder is made at.
  KeptNamesOs(this._inner, {required this._durability});

  final FileSystemOs _inner;
  final Durability _durability;

  /// Canonical full path to actual full path, one entry per kept name.
  final Map<String, String> _entries = {};

  /// A canonical folder to the actual folders that hold some of its entries
  /// when those differ: a merge that did not finish. Kept until [keep] is
  /// called again, since a delete drops the entry a flush would need.
  final Map<String, Set<String>> _twins = {};

  _Index? _index;

  _Index get _shadowIndex => _index ??= _Index(_entries);

  /// Whether no name is kept and no merged folder is left to flush. A delete
  /// can drop the last entry of a merge while its folders still need a flush.
  bool get isEmpty => _entries.isEmpty && _twins.isEmpty;

  /// Makes [entries] the failure set: canonical full path to actual full path.
  /// An entry whose two paths are equal names nothing to move, so it is
  /// dropped.
  ///
  /// The walk gives no folder entry to a plain folder whose canonical folder
  /// already exists (a merge that did not finish): only the names below it get
  /// entries. This port does not look at the disk here, so the walk keeps that
  /// rule; a folder entry over an existing canonical folder is not checked.
  void keep(Map<String, String> entries) {
    _entries
      ..clear()
      ..addAll({
        for (final entry in entries.entries)
          if (entry.key != entry.value) entry.key: entry.value,
      });
    _index = null;
    _twins.clear();
    for (final entry in _entries.entries) {
      final canonical = parentOf(entry.key);
      final actual = parentOf(entry.value);
      if (canonical != actual) {
        (_twins[canonical] ??= {}).add(actual);
      }
    }
  }

  // ── Resolution ──

  /// The entries at or above [path], outermost first.
  List<String> _chain(String path) {
    final keys = <String>[];
    if (_entries.isEmpty || path.isEmpty) return keys;
    var end = path.indexOf('/', 1);
    while (true) {
      final key = end < 0 ? path : path.substring(0, end);
      if (_entries.containsKey(key)) keys.add(key);
      if (end < 0) return keys;
      end = path.indexOf('/', end + 1);
    }
  }

  /// The longest entry at or above [path], or null.
  String? _entryKey(String path) => _chain(path).lastOrNull;

  /// Settles the entries at or above [path] against the disk, outermost first.
  /// A folder entry whose actual path is gone while its canonical folder exists
  /// was renamed to that folder by another instance: the entries below it are
  /// rebased as the rename moved them. Any other gone entry is dropped.
  Future<void> _reconcile(String path) async {
    for (final key in _chain(path)) {
      final actual = _entries[key];
      if (actual == null || await _live(actual)) continue;
      if (await _inner.folderExists(key)) _moveBelow(actual, key);
      _drop(key);
    }
  }

  /// The actual path of [raw] by the entries alone, with no look at the disk.
  String _mapped(String raw) {
    final path = _bare(raw);
    final key = _entryKey(path);
    return key == null ? path : _entries[key]! + path.substring(key.length);
  }

  /// The actual path that answers for [raw], or null when it names no file: a
  /// guard name the folder does not hold as spelled.
  Future<String?> _where(String raw) async {
    if (_entries.isEmpty) return raw;
    final path = _bare(raw);
    await _reconcile(path);
    final key = _entryKey(path);
    if (key != null) return _entries[key]! + path.substring(key.length);
    return await _guardEntry(path) == null ? path : null;
  }

  /// The actual path of [path]; throws the missing-file error when it names no
  /// file.
  Future<String> _found(String path) async {
    final actual = await _where(path);
    if (actual == null) throw _absent(path);
    return actual;
  }

  /// Runs [act] on the actual path of [path], or answers [absent] when [path]
  /// names no file.
  Future<T> _onPath<T>(
    String path,
    T absent,
    Future<T> Function(String actual) act,
  ) async {
    final actual = await _where(path);
    return actual == null ? absent : act(actual);
  }

  /// The canonical path of the entry a component of [path] shadows on a folding
  /// volume, or null when no component does. A component shadows when no entry
  /// names it, an entry's actual name lowers to it, and its folder does not
  /// hold it as spelled.
  Future<String?> _guardEntry(String path) async {
    final parts = path.split('/');
    for (var i = 0; i < parts.length; i++) {
      final name = parts[i];
      if (name.isEmpty) continue;
      if (_entryKey(parts.sublist(0, i + 1).join('/')) != null) continue;
      final folder = _mapped(parts.sublist(0, i).join('/'));
      final shadows =
          _shadowIndex.shadows['$folder/${name.toLowerCase()}'] ?? const [];
      for (final canonical in shadows) {
        if (nameOf(_entries[canonical]!) == name) continue;
        if (await _spelledIn(folder, name)) break;
        return canonical;
      }
    }
    return null;
  }

  /// Whether the folder at [folder] holds [name] exactly as spelled.
  Future<bool> _spelledIn(String folder, String name) async {
    if (!await _inner.folderExists(folder)) return false;
    final listed = await _inner.listFolder(folder, recursive: false).toList();
    return listed.any((entry) => nameOf(entry.path) == name);
  }

  Future<bool> _live(String path) async =>
      await _inner.fileExists(path) || await _inner.folderExists(path);

  void _drop(String key) {
    _entries.remove(key);
    _index = null;
  }

  /// Drops the entries at or below [raw]: the path left the store by a move or
  /// a delete.
  void _forget(String raw) {
    final path = _bare(raw);
    _entries.removeWhere((key, _) => key == path || key.startsWith('$path/'));
    _index = null;
  }

  PathNotFoundException _absent(String path) => PathNotFoundException(
    path,
    const OSError('No such file or directory', 2),
  );

  // ── Creates: a path is settled before it is written ──

  /// Runs [act] on [raw] once the entries it covers are settled. A body and its
  /// sidecar move body first: the body's folder is flushed between the two
  /// renames, so the disk never holds a canonical sidecar beside a plain body.
  Future<T> _create<T>(
    String raw,
    Future<T> Function(String canonical) act,
  ) async {
    if (_entries.isEmpty) return act(raw);
    final path = _bare(raw);
    final body = path.endsWith(sidecarSuffix)
        ? path.substring(0, path.length - sidecarSuffix.length)
        : null;
    if (body != null && _entryKey(body) != null) {
      await _settle(body);
      await _flushParentOf(body);
    }
    final pairedBody = body == null && _entryKey(path) != null;
    await _settle(path);
    final sidecar = '$path$sidecarSuffix';
    if (body == null && _entryKey(sidecar) != null) {
      if (pairedBody) await _flushParentOf(path);
      await _settle(sidecar);
    }
    return act(path);
  }

  /// Renames each entry that [path] covers, outermost first, and the entry of a
  /// guard, until none is left.
  Future<void> _settle(String path) async {
    await _reconcile(path);
    while (true) {
      final chain = _chain(path);
      if (chain.isNotEmpty) {
        await _renameBack(chain.first);
        continue;
      }
      final guard = await _guardEntry(path);
      if (guard == null) return;
      await _renameBack(guard);
    }
  }

  /// Renames the kept name at [key] to its canonical name. A name that is gone
  /// was renamed by another instance: it is dropped. A folder's entries below
  /// it follow it to the new actual path.
  Future<void> _renameBack(String key) async {
    final actual = _entries[key]!;
    if (!await _live(actual)) {
      _drop(key);
      return;
    }
    if (await _inner.folderExists(actual)) {
      await _inner.renameFolder(actual, key);
      _moveBelow(actual, key);
    } else {
      await _inner.renameOver(actual, key);
    }
    _drop(key);
  }

  /// Moves the actual paths of the entries under the folder at [from] to [to],
  /// the folder having been renamed. An entry whose actual path now equals its
  /// canonical one names nothing to move, and is dropped.
  void _moveBelow(String from, String to) {
    final prefix = '$from/';
    _entries
      ..updateAll(
        (key, actual) => actual.startsWith(prefix)
            ? '$to/${actual.substring(prefix.length)}'
            : actual,
      )
      ..removeWhere((key, actual) => key == actual);
    _index = null;
  }

  Future<void> _flushParentOf(String path) => _inner.flush(
    files: const [],
    folders: [parentOf(path)],
    level: _durability,
  );

  /// Runs [act] from the actual path of [from] to [to], settling [to] first.
  /// The source is checked before anything is renamed, so a missing source
  /// changes nothing.
  Future<T> _createFrom<T>(
    String from,
    String to,
    Future<T> Function(String actualFrom, String canonicalTo) act,
  ) async {
    await _found(from);
    return _create(to, (canonical) async => act(await _found(from), canonical));
  }

  // ── Listing ──

  /// The entries of the folder at [raw] under their canonical names. A merge
  /// that did not finish lists both sources, and an entry wins a name that both
  /// hold.
  Future<List<FolderEntry>> _list(String raw, {required bool recursive}) async {
    final path = _bare(raw);
    final found = await _where(path);
    final actual = found ?? path;
    final index = _shadowIndex;
    final listed = <String, FolderEntry>{};
    final exists = found != null && await _inner.folderExists(actual);
    // A missing folder lists as empty, as the port's listing does.
    if (!exists && !index.subfolders.containsKey(path)) return const [];
    if (exists) {
      for (final item
          in await _inner.listFolder(actual, recursive: false).toList()) {
        final own = '$path/${nameOf(item.path)}';
        final mapped = index.canonicalOf['$actual/${nameOf(item.path)}'];
        final canonical = mapped != null && mapped.startsWith('$path/')
            ? mapped
            : own;
        _showUnder(listed, path, canonical, isFile: item.isFile);
      }
    }
    for (final child in index.children[path] ?? const <String>[]) {
      await _reconcile(child);
      final where = _entries[child];
      if (where == null || parentOf(where) == actual) continue;
      _showUnder(listed, path, child, isFile: await _inner.fileExists(where));
    }
    for (final sub in index.subfolders[path] ?? const <String>{}) {
      if (index.entryKeys.contains(sub)) continue;
      _showUnder(listed, path, sub, isFile: false, replace: false);
    }
    final out = listed.values.toList();
    if (recursive) {
      for (final entry in out.toList()) {
        if (!entry.isFile) {
          out.addAll(await _list(entry.path, recursive: true));
        }
      }
    }
    return out;
  }

  /// Shows in the listing [listed] of [path] the name that [canonical] gives
  /// below it: its first segment, which is a file only when that segment is the
  /// whole name. A name split over folders no disk holds shows its first
  /// folder.
  void _showUnder(
    Map<String, FolderEntry> listed,
    String path,
    String canonical, {
    required bool isFile,
    bool replace = true,
  }) {
    final below = canonical.startsWith('$path/')
        ? canonical.substring(path.length + 1)
        : nameOf(canonical);
    final slash = below.indexOf('/');
    final name = slash < 0 ? below : below.substring(0, slash);
    if (!replace && listed.containsKey(name)) return;
    listed[name] = FolderEntry(
      path: '$path/$name',
      isFile: slash < 0 && isFile,
    );
  }

  // ── The port ──

  @override
  String systemPath(String path) => _inner.systemPath(_mapped(path));

  @override
  Uri fileUri(String path) => _inner.fileUri(_mapped(path));

  @override
  bool get dropsTrailingDots => _inner.dropsTrailingDots;

  @override
  bool get olderWriteDeletedFirst => _inner.olderWriteDeletedFirst;

  @override
  String baseOf(String given) => _inner.baseOf(given);

  /// Deletes the file [path] names. A kept name whose canonical name is also a
  /// file of its own is a merge that did not finish: the older object at that
  /// name is the same key's, and it goes with the kept one, or the key would
  /// come back.
  @override
  Future<void> deleteFile(String path) async {
    final actual = await _where(path);
    if (actual == null) return;
    // The older copy goes first, and its folder is flushed before the newer
    // file goes: a power cut may keep the later delete and lose the earlier,
    // and then the older object would come back under the key.
    if (actual != _bare(path) && await _inner.fileExists(_bare(path))) {
      await _inner.deleteFile(_bare(path));
      await _inner.flush(
        files: const [],
        folders: [parentOf(_bare(path))],
        level: _durability,
      );
    }
    await _inner.deleteFile(actual);
    _forget(path);
  }

  /// Deletes the folder [path]. With [recursive], the actual files and folders
  /// of the kept names below it go too, though they lie in other folders.
  @override
  Future<void> deleteFolder(String path, {required bool recursive}) async {
    final actual = await _where(path);
    if (actual == null) return;
    if (recursive) {
      final below = _bare(path);
      for (final entry in _entries.entries.toList()) {
        if (!entry.key.startsWith('$below/')) continue;
        if (!await _live(entry.value)) continue;
        if (await _inner.folderExists(entry.value)) {
          await _inner.deleteFolder(entry.value, recursive: true);
        } else {
          await _inner.deleteFile(entry.value);
        }
      }
    }
    await _inner.deleteFolder(actual, recursive: recursive);
    _forget(path);
  }

  @override
  Future<void> renameOver(String fromPath, String toPath) async {
    await _createFrom(fromPath, toPath, _inner.renameOver);
    _forget(fromPath);
  }

  @override
  Future<void> renameFolder(String fromPath, String toPath) async {
    await _createFrom(fromPath, toPath, _inner.renameFolder);
    _forget(fromPath);
  }

  @override
  bool isFolderInUse(FileSystemException error) => _inner.isFolderInUse(error);

  @override
  bool isCrossDevice(FileSystemException error) => _inner.isCrossDevice(error);

  @override
  Future<bool> keepsOrder(String first, {required String? then}) =>
      _inner.keepsOrder(first, then: then);

  @override
  bool isPathTooLong(FileSystemException error) => _inner.isPathTooLong(error);

  @override
  bool isAbsent(FileSystemException error) => _inner.isAbsent(error);

  @override
  bool isFolderGone(FileSystemException error) => _inner.isFolderGone(error);

  @override
  bool mayBeFolderGoing(FileSystemException error) =>
      _inner.mayBeFolderGoing(error);

  @override
  Future<bool> sameFile(String pathA, String pathB) async =>
      _inner.sameFile(await _found(pathA), await _found(pathB));

  @override
  Future<void> sweepTombstones(
    String baseDir, {
    required bool Function(String path) isTombstone,
  }) => _inner.sweepTombstones(baseDir, isTombstone: isTombstone);

  @override
  Future<bool> excludeFromBackup(String directoryPath) =>
      _inner.excludeFromBackup(directoryPath);

  @override
  Future<void> removeOwnExclusion(String directoryPath) =>
      _inner.removeOwnExclusion(directoryPath);

  @override
  Future<List<String>> createFolder(String path) =>
      _create(path, _inner.createFolder);

  @override
  Future<bool> fileExists(String path) =>
      _onPath(path, false, _inner.fileExists);

  @override
  Future<bool> folderExists(String path) =>
      _onPath(path, false, _inner.folderExists);

  @override
  Future<FileFacts?> statFile(String path) =>
      _onPath<FileFacts?>(path, null, _inner.statFile);

  @override
  Future<DateTime?> statFolder(String path) =>
      _onPath<DateTime?>(path, null, _inner.statFolder);

  @override
  Future<Uint8List> readFile(String path) async =>
      _inner.readFile(await _found(path));

  @override
  Future<Uint8List> readFilePrefix(String path, {required int max}) async =>
      _inner.readFilePrefix(await _found(path), max: max);

  @override
  Stream<List<int>> openRead(String path) =>
      _entries.isEmpty ? _inner.openRead(path) : _openKept(path);

  Stream<List<int>> _openKept(String path) async* {
    yield* _inner.openRead(await _found(path));
  }

  @override
  Future<Uint8List> readFileRange(
    String path, {
    required int start,
    required int length,
  }) async =>
      _inner.readFileRange(await _found(path), start: start, length: length);

  @override
  Future<void> writeFile(String path, Uint8List bytes) =>
      _create(path, (canonical) => _inner.writeFile(canonical, bytes));

  @override
  Future<FileWriter> openWrite(String path) => _create(path, _inner.openWrite);

  @override
  Future<void> copyFile(String fromPath, String toPath) =>
      _createFrom(fromPath, toPath, _inner.copyFile);

  @override
  Stream<FolderEntry> listFolder(String path, {required bool recursive}) =>
      _entries.isEmpty
      ? _inner.listFolder(path, recursive: recursive)
      : _listKept(path, recursive: recursive);

  /// Asked of a volume's folder, whose names are never kept ones.
  @override
  Stream<String> linksUnder(String path) => _inner.linksUnder(path);

  Stream<FolderEntry> _listKept(String path, {required bool recursive}) async* {
    for (final entry in await _list(path, recursive: recursive)) {
      yield entry;
    }
  }

  @override
  Future<String> createTempFolder(String prefix) =>
      _inner.createTempFolder(prefix);

  @override
  Future<void> flush({
    required List<String> files,
    required List<String> folders,
    required Durability level,
  }) async {
    if (isEmpty) {
      return _inner.flush(files: files, folders: folders, level: level);
    }
    final fileNames = [for (final file in files) await _found(file)];
    final folderNames = <String>{};
    for (final folder in folders) {
      folderNames.add(await _found(folder));
      final twins = _twins[folder];
      if (twins == null) continue;
      for (final twin in twins) {
        if (await _inner.folderExists(twin)) folderNames.add(twin);
      }
      if (await _inner.folderExists(folder)) folderNames.add(folder);
    }
    return _inner.flush(
      files: fileNames,
      folders: folderNames.toList(),
      level: level,
    );
  }

  @override
  Future<void> hardLink(String existingPath, String linkPath) =>
      _createFrom(existingPath, linkPath, _inner.hardLink);

  @override
  Future<HeldFile?> holdOpen(String path) async =>
      _inner.holdOpen(await _found(path));

  @override
  bool isStoreFull(FileSystemException error) => _inner.isStoreFull(error);

  @override
  bool isReadOnlyVolume(FileSystemException error) =>
      _inner.isReadOnlyVolume(error);

  @override
  bool isFlushRefusal(FileSystemException error) =>
      _inner.isFlushRefusal(error);

  @override
  Future<void> overwriteFile(String path, Uint8List bytes) =>
      _create(path, (canonical) => _inner.overwriteFile(canonical, bytes));

  @override
  Future<StoreLock> lockFile(
    String path, {
    Duration wait = storeLockWait,
    bool shared = false,
  }) => _create(
    path,
    (canonical) => _inner.lockFile(canonical, wait: wait, shared: shared),
  );

  /// The file is one of cellar's own, whose names are never kept.
  @override
  LockFile openLockFile(String path) => _inner.openLockFile(path);

  @override
  Future<bool?> isLockFree(String path) => _inner.isLockFree(path);

  @override
  Future<bool> deleteFreeLock(String path) => _inner.deleteFreeLock(path);

  @override
  bool get lockSupported => _inner.lockSupported;

  @override
  SystemCrc32? get systemCrc32 => _inner.systemCrc32;

  @override
  bool get cacheRootIsCleanedFileByFile => _inner.cacheRootIsCleanedFileByFile;

  @override
  Future<void> setModified(String path, DateTime time) =>
      _create(path, (canonical) => _inner.setModified(canonical, time));

  @override
  DateTime now() => _inner.now();

  @override
  Duration monotonic() => _inner.monotonic();
}
