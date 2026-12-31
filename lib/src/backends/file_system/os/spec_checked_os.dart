/// The file-system door: a [FileSystemOs] that checks every path a changing
/// call names against the file-system spec, relative to the bucket's base
/// folder, before it reaches the disk. A name a call creates or fills is one of
/// the current spec. A name a call takes away (a delete, the source of a
/// rename) may also be one an older format wrote. Every other member is
/// forwarded unchanged. The backend holds this door and never a bare
/// [FileSystemOs].
library;

import 'dart:io' show FileSystemException;
import 'dart:typed_data';

import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/contract/durability.dart';
import 'package:cellar/src/format/name_check.dart';
import 'package:cellar/src/format/record_check.dart' show FormatSpecViolation;
import 'package:cellar/src/format/specs.dart' show formatSpecs;
import 'package:cellar/src/foundation/crc32.dart';
import 'package:cellar/src/rules/key_validation.dart'
    show reservedFolderName, tombstoneSuffix, writeTempSuffix;

/// A [FileSystemOs] for one bucket whose files live under the base folder.
final class SpecCheckedFileSystemOs implements FileSystemOs {
  /// The door in front of [_inner] for the folder given as `base`.
  SpecCheckedFileSystemOs(this._inner, {required this._base});

  final FileSystemOs _inner;

  /// The bucket's base folder, as the backend names it.
  final String _base;

  /// The current file-system spec, the one a changing name must match.
  static final _spec = formatSpecs['file_system']!.last;

  /// The oldest file-system spec: the names a store may still hold when a
  /// newer build opens it.
  static final _oldest = formatSpecs['file_system']!.first;

  /// Whether a whole-bucket clear is running (see [clearingReserved]).
  bool _clearing = false;

  /// Runs [body], a whole-bucket clear of the reserved folder, which removes
  /// the names the spec does not list as well: a newer minor's, which only a
  /// clear may take away. Nothing else is let through by it, and only inside
  /// the reserved folder.
  Future<T> clearingReserved<T>(Future<T> Function() body) async {
    _clearing = true;
    try {
      return await body();
    } finally {
      _clearing = false;
    }
  }

  /// Whether [path] lies in the reserved folder while a clear runs.
  bool _clearsReserved(String path) =>
      _clearing && path.startsWith('$_base/$reservedFolderName/');

  /// Checks a [path] that [call] takes away: a name of the current spec, or one
  /// the first format wrote. Inside the reserved folder, which the first format
  /// did not have, only the current spec counts, except in a clear.
  void _checkLeaving(String path, String call) {
    if (_clearsReserved(path)) return;
    if (path.startsWith('$_base/')) {
      final relative = path.substring(_base.length + 1);
      if (relative != reservedFolderName &&
          !relative.startsWith('$reservedFolderName/') &&
          ruleFor(_oldest, relative) != null) {
        return;
      }
    }
    _check(path, call);
  }

  /// Whether the format lists the name of [path], which lies in the reserved
  /// folder. Everything in that folder with another name was put there by
  /// someone else, a file manager or an application, and is not cellar's to
  /// delete or rename: every sweep that lists a folder of cellar's asks this
  /// first and leaves the name alone.
  bool isOwnName(String path) {
    final relative = path.substring(_base.length + 1);
    return _ownNames.any((name) => name.hasMatch(relative));
  }

  /// The rules of the format for the names in the reserved folder. A sweep asks
  /// at every open, so the rules of the objects are not tried.
  static final List<RegExp> _ownNames = [
    for (final rule in _spec.names)
      if (rule.pattern.startsWith('^${RegExp.escape(reservedFolderName)}/'))
        RegExp(rule.pattern),
  ];

  /// Whether the file at [path] is a tombstone of this format, or outside the
  /// reserved folder one of the first format's. A file in the folder of an
  /// engine is the engine's, whatever its name.
  bool isTombstone(String path) {
    final relative = path.substring(_base.length + 1);
    if (_engineFile.hasMatch(relative)) return false;
    if (_tombstoneName.hasMatch(relative)) return true;
    // The first format's rule asks for the marker too, and a sweep asks of every
    // name in the store: the look for the marker is a hundred times cheaper.
    return relative.contains(tombstoneSuffix) &&
        !relative.startsWith('$reservedFolderName/') &&
        ruleFor(_oldest, relative)?.id == _tombstone;
  }

  static const String _tombstone = 'tombstone';

  /// Whether the file at [path], outside the reserved folder, is a write temp
  /// of the first format's.
  bool isOlderWriteTemp(String path) {
    final relative = path.substring(_base.length + 1);
    // The marker first, as in [isTombstone].
    return relative.contains(writeTempSuffix) &&
        !relative.startsWith('$reservedFolderName/') &&
        ruleFor(_oldest, relative)?.id == 'writeTemp';
  }

  /// The name of a tombstone of this format, in any folder.
  static final RegExp _tombstoneName = RegExp(
    '(?:^|/)${RegExp.escape(tombstoneSuffix)}[0-9a-f]{16}\$',
  );

  static final RegExp _engineFile = RegExp(
    '^${RegExp.escape(reservedFolderName)}/volumes/.*/\\.v[0-9a-f]{16}/data/',
  );

  /// Checks that [path] names something the file-system spec lists, relative
  /// to the base folder. [baseAllowed] lets the base folder itself through,
  /// for the calls that act on it (creating it, the backup exclusion).
  void _check(String path, String call, {bool baseAllowed = false}) {
    if (_clearsReserved(path)) return;
    if (path == _base) {
      if (baseAllowed) return;
      checkChangingName(_spec, '', call: call);
      return;
    }
    if (!path.startsWith('$_base/')) {
      final base = _inner.systemPath(_base);
      throw FormatSpecViolation('file_system names', [
        '$call changes ${_inner.systemPath(path)}, outside the base folder $base',
      ]);
    }
    checkChangingName(_spec, path.substring(_base.length + 1), call: call);
  }

  /// Renames the folder [fromPath] of this door's base to [toPath] in
  /// [target]'s base, in one rename: each side is checked by its own door, then
  /// the rename runs once. A cross-bucket rename removes the source name, so
  /// both sides change.
  Future<void> renameFolderInto(
    SpecCheckedFileSystemOs target,
    String fromPath,
    String toPath,
  ) {
    _checkLeaving(fromPath, 'renameFolder');
    target._check(toPath, 'renameFolder');
    return _inner.renameFolder(fromPath, toPath);
  }

  @override
  String systemPath(String path) => _inner.systemPath(path);

  @override
  Uri fileUri(String path) => _inner.fileUri(path);

  @override
  bool get dropsTrailingDots => _inner.dropsTrailingDots;

  @override
  bool get olderWriteDeletedFirst => _inner.olderWriteDeletedFirst;

  @override
  String baseOf(String given) => _inner.baseOf(given);

  @override
  Future<void> deleteFile(String path) {
    _checkLeaving(path, 'deleteFile');
    return _inner.deleteFile(path);
  }

  @override
  Future<void> renameOver(String fromPath, String toPath) {
    _checkLeaving(fromPath, 'renameOver');
    _check(toPath, 'renameOver');
    return _inner.renameOver(fromPath, toPath);
  }

  /// Renames [fromPath] over [toPath], both plain names of the oldest spec: the
  /// names rung's pair move, which gives a sidecar its body's own spelling
  /// before the body moves. The current spec gives no name to a plain key.
  Future<void> renameOverPlain(String fromPath, String toPath) {
    _checkLeaving(fromPath, 'renameOver');
    _checkLeaving(toPath, 'renameOver');
    return _inner.renameOver(fromPath, toPath);
  }

  @override
  Future<void> renameFolder(String fromPath, String toPath) {
    _checkLeaving(fromPath, 'renameFolder');
    _check(toPath, 'renameFolder');
    return _inner.renameFolder(fromPath, toPath);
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
  Future<bool> sameFile(String pathA, String pathB) =>
      _inner.sameFile(pathA, pathB);

  @override
  Future<void> sweepTombstones(
    String baseDir, {
    required bool Function(String path) isTombstone,
  }) {
    _check(baseDir, 'sweepTombstones', baseAllowed: true);
    return _inner.sweepTombstones(baseDir, isTombstone: isTombstone);
  }

  @override
  Future<bool> excludeFromBackup(String directoryPath) {
    _check(directoryPath, 'excludeFromBackup', baseAllowed: true);
    return _inner.excludeFromBackup(directoryPath);
  }

  @override
  Future<void> removeOwnExclusion(String directoryPath) {
    _check(directoryPath, 'removeOwnExclusion', baseAllowed: true);
    return _inner.removeOwnExclusion(directoryPath);
  }

  @override
  Future<List<String>> createFolder(String path) {
    _check(path, 'createFolder', baseAllowed: true);
    return _inner.createFolder(path);
  }

  @override
  Future<bool> fileExists(String path) => _inner.fileExists(path);

  @override
  Future<bool> folderExists(String path) => _inner.folderExists(path);

  @override
  Future<FileFacts?> statFile(String path) => _inner.statFile(path);

  @override
  Future<DateTime?> statFolder(String path) => _inner.statFolder(path);

  @override
  Future<Uint8List> readFile(String path) => _inner.readFile(path);

  @override
  Future<Uint8List> readFilePrefix(String path, {required int max}) =>
      _inner.readFilePrefix(path, max: max);

  @override
  Stream<List<int>> openRead(String path) => _inner.openRead(path);

  @override
  Future<Uint8List> readFileRange(
    String path, {
    required int start,
    required int length,
  }) => _inner.readFileRange(path, start: start, length: length);

  @override
  Future<void> writeFile(String path, Uint8List bytes) {
    _check(path, 'writeFile');
    return _inner.writeFile(path, bytes);
  }

  @override
  Future<FileWriter> openWrite(String path) {
    _check(path, 'openWrite');
    return _inner.openWrite(path);
  }

  @override
  Future<void> copyFile(String fromPath, String toPath) {
    _check(toPath, 'copyFile');
    return _inner.copyFile(fromPath, toPath);
  }

  @override
  Stream<FolderEntry> listFolder(String path, {required bool recursive}) =>
      // Not an async* function, which makes several objects for every name: in a
      // large folder their collection takes longer than any work on the names.
      _inner.listFolder(path, recursive: recursive).map((entry) {
        _checkListed(path, entry.path);
        return entry;
      });

  @override
  Stream<String> linksUnder(String path) async* {
    await for (final link in _inner.linksUnder(path)) {
      _checkListed(path, link);
      yield link;
    }
  }

  /// Refuses a listed path that is not below the asked folder, or that has an
  /// empty name in it: the system answered something the spec cannot hold.
  void _checkListed(String asked, String listed) {
    // The place of the `/` before the first name below the asked folder.
    final slash = asked.endsWith('/') ? asked.length - 1 : asked.length;
    if (!listed.startsWith(asked) ||
        !listed.startsWith('/', slash) ||
        listed.endsWith('/') ||
        listed.indexOf('//', slash) >= 0) {
      throw FormatSpecViolation('file_system names', [
        'a listing of $asked gives $listed, which is not a name below it',
      ]);
    }
  }

  @override
  Future<void> deleteFolder(String path, {required bool recursive}) {
    _checkLeaving(path, 'deleteFolder');
    return _inner.deleteFolder(path, recursive: recursive);
  }

  /// Refused: a temp folder lies under the system's temp folder, outside every
  /// base folder, and no store creates one.
  @override
  Future<String> createTempFolder(String prefix) => throw FormatSpecViolation(
    'file_system names',
    ['createTempFolder creates a folder outside the base folder $_base'],
  );

  @override
  Future<void> flush({
    required List<String> files,
    required List<String> folders,
    required Durability level,
  }) => _inner.flush(files: files, folders: folders, level: level);

  @override
  Future<void> hardLink(String existingPath, String linkPath) {
    _check(linkPath, 'hardLink');
    return _inner.hardLink(existingPath, linkPath);
  }

  @override
  Future<HeldFile?> holdOpen(String path) => _inner.holdOpen(path);

  @override
  bool isStoreFull(FileSystemException error) => _inner.isStoreFull(error);

  @override
  bool isReadOnlyVolume(FileSystemException error) =>
      _inner.isReadOnlyVolume(error);

  @override
  bool isFlushRefusal(FileSystemException error) =>
      _inner.isFlushRefusal(error);

  @override
  Future<void> overwriteFile(String path, Uint8List bytes) {
    _check(path, 'overwriteFile');
    return _inner.overwriteFile(path, bytes);
  }

  @override
  Future<StoreLock> lockFile(
    String path, {
    Duration wait = storeLockWait,
    bool shared = false,
  }) {
    _check(path, 'lockFile');
    return _inner.lockFile(path, wait: wait, shared: shared);
  }

  @override
  LockFile openLockFile(String path) {
    _check(path, 'openLockFile');
    return _inner.openLockFile(path);
  }

  @override
  Future<bool?> isLockFree(String path) {
    _check(path, 'isLockFree');
    return _inner.isLockFree(path);
  }

  @override
  Future<bool> deleteFreeLock(String path) {
    _check(path, 'deleteFreeLock');
    return _inner.deleteFreeLock(path);
  }

  @override
  bool get lockSupported => _inner.lockSupported;

  @override
  SystemCrc32? get systemCrc32 => _inner.systemCrc32;

  @override
  bool get cacheRootIsCleanedFileByFile => _inner.cacheRootIsCleanedFileByFile;

  @override
  Future<void> setModified(String path, DateTime time) {
    _check(path, 'setModified');
    return _inner.setModified(path, time);
  }

  @override
  DateTime now() => _inner.now();

  @override
  Duration monotonic() => _inner.monotonic();
}
