/// Windows quirk: files can't be deleted (or replaced by a rename) while a
/// handle is open — `ERROR_SHARING_VIOLATION`, where POSIX would
/// succeed. Deletes rename to a tombstone first, then reap; leftovers are
/// swept later. The rename to a tombstone is allowed only while every open
/// handle shares delete access, and a handle `dart:io` opens does not: a
/// file that a `dart:io` handle holds refuses the tombstone too, so each
/// delete and rename is tried again for a bounded time ([retryWhileShared])
/// when a handle from another program does not share delete access, and a
/// handle held longer than that fails the change.
///
/// A rename over a file always replaces it in one step, so its name is never
/// absent: a rename with POSIX semantics
/// ([Win32Calls.replaceWithPosixSemantics]) first, and the SDK's rename only
/// when the volume refuses that operation.
///
/// Flushing: a file's data is written from the cache by
/// `NtFlushBuffersFileEx(..., FLUSH_FLAGS_NO_SYNC)`, and the device cache is
/// flushed once per call by `FlushFileBuffers` on the last file the call
/// names. Both durability levels make that one device flush. A folder flush
/// is a no-op: the SDK renames with `MOVEFILE_WRITE_THROUGH`, so a rename has
/// reached the disk when it returns, and a delete is a rename to a tombstone
/// first.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:cellar/src/backends/file_system/file_system_paths.dart'
    show baseForm;
import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/platform/windows/retry_while_shared.dart';
import 'package:cellar/src/backends/file_system/os/platform/windows/win32_calls.dart';
import 'package:cellar/src/backends/file_system/os/platform/windows/win32_numbers.dart';
import 'package:cellar/src/backends/file_system/os/platform/windows/windows_separators.dart';
import 'package:cellar/src/backends/file_system/os/shared/dart_io/dart_io_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/shared/dart_io/no_backup_exclusion.dart';
import 'package:cellar/src/backends/file_system/os/store_lock.dart';
import 'package:cellar/src/contract/durability.dart';
import 'package:cellar/src/foundation/random_hex.dart';
import 'package:cellar/src/rules/key_validation.dart' as keys;

/// The path the Windows API takes for [path]. A short path is given as it is. A
/// longer absolute one gets the `\\?\` form, which lifts the 260-character
/// limit: `C:\…` becomes `\\?\C:\…`, and `\\server\share` becomes
/// `\\?\UNC\server\share`. Windows resolves nothing in that form, so `.`, `..`
/// and doubled separators are resolved here first. A path that has the form
/// already, or a relative one, is kept.
String winApiPath(String path) {
  final native = path.replaceAll('/', r'\');
  if (native.length <= win32LongestPlainPath) return path;
  return _longForm(native);
}

/// The long form of an absolute [native] path: `\\?\C:\…`, or
/// `\\?\UNC\server\share\…`. Windows resolves nothing under the prefix, so `.`,
/// `..` and empty names are resolved here, never climbing over the drive or the
/// share. A path that has the form already, or is relative, is kept.
String _longForm(String native) {
  if (native.startsWith(r'\\?\') || native.startsWith(r'\\.\')) return native;
  if (native.startsWith(r'\\')) {
    return r'\\?\UNC\' + _resolved(native.substring(2), keep: 2);
  }
  final absolute = RegExp(r'^[a-zA-Z]:\\').hasMatch(native);
  if (!absolute) return native;
  final drive = _resolved(native, keep: 1);
  // A drive alone is still a root: `C:` is `C:\`.
  return r'\\?\' + (drive.length == 2 ? '$drive\\' : drive);
}

/// The path a listing of [path] is asked with, always in the `\\?\` form,
/// however short the folder: `C:/x` becomes `\\?\C:\x`, and `//s/x` becomes
/// `\\?\UNC\s\x`. A listing without the form misses every entry whose full path
/// is over 260 characters. A path of another system, which a test of this port
/// on that system lists, has no such form and stays as it is.
String listingPath(String path) {
  final long = _longForm(path.replaceAll('/', r'\'));
  return long.startsWith(r'\\') ? long : path;
}

/// The entry [listed], which a listing of [asked] gave in the form
/// [listingPath] makes, in cellar's form. Throws a [StateError] when [listed]
/// is not below [asked]: the system answered for another folder.
String listedForm(String listed, String asked) {
  final prefix = listingPath(asked).replaceAll('/', r'\');
  final stem = prefix.endsWith(r'\') ? prefix : '$prefix\\';
  final native = listed.replaceAll('/', r'\');
  if (!native.startsWith(stem)) {
    throw StateError('a listing of $asked gives $listed, not below it');
  }
  final below = native.substring(stem.length).replaceAll(r'\', '/');
  return asked.endsWith('/') ? '$asked$below' : '$asked/$below';
}

/// [path] with `.`, `..` and empty names resolved; the first [keep] names, the
/// drive or the server and its share, are never climbed over.
String _resolved(String path, {required int keep}) {
  final names = <String>[];
  for (final name in path.split(r'\')) {
    if (name.isEmpty || name == '.') continue;
    if (name == '..') {
      if (names.length > keep) names.removeLast();
      continue;
    }
    names.add(name);
  }
  return names.join(r'\');
}

/// See library doc — the delete/rename overrides.
class WindowsFileSystemOs extends DartIoFileSystemOs with NoBackupExclusion {
  /// Creates the Windows port over `calls`, the Windows calls beyond `dart:io`:
  /// the real ones (`Win32FfiCalls`) where cellar runs on Windows, a test's own
  /// elsewhere.
  WindowsFileSystemOs({required this._calls});

  final Win32Calls _calls;

  /// What the name of a tombstone begins with; random hex follows, so two
  /// leftovers never have one name. A write refuses a key with a segment that
  /// contains it, so a tombstone never collides with an object.
  static const String tombstoneSuffix = keys.tombstoneSuffix;

  @override
  String systemPath(String path) => windowsSeparators(path);

  @override
  Uri fileUri(String path) => Uri.file(systemPath(path), windows: true);

  @override
  bool get dropsTrailingDots => true;

  @override
  String baseOf(String given) =>
      baseForm(given, windows: true, cwd: Directory.current.path);

  @override
  bool isStoreFull(FileSystemException error) {
    final code = error.osError?.errorCode;
    return code == diskFull || code == handleDiskFull;
  }

  @override
  bool isReadOnlyVolume(FileSystemException error) =>
      error.osError?.errorCode == writeProtect;

  /// Folders are never flushed on Windows (see [flush]), so no flush of one
  /// is refused for a reason of its own.
  @override
  bool isFlushRefusal(FileSystemException error) => false;

  /// A folder rename that an open file blocks answers a sharing violation or
  /// access denied. Access denied is also what a permission failure answers,
  /// and the two cannot be told apart from the error: both leave the folder
  /// where it was, which is what `VolumeInUseError` promises.
  @override
  bool isFolderInUse(FileSystemException error) {
    final code = error.osError?.errorCode;
    return code == windowsSharingViolation || code == windowsAccessDenied;
  }

  @override
  bool isCrossDevice(FileSystemException error) =>
      error.osError?.errorCode == notSameDevice;

  @override
  bool isPathTooLong(FileSystemException error) {
    final code = error.osError?.errorCode;
    return code == filenameExceedsRange || code == bufferOverflow;
  }

  /// A lock on Windows is mandatory: it refuses a read or a write of the
  /// locked bytes through any other handle. The lock is taken on one byte far
  /// beyond the content of a lock file, so the file stays readable and
  /// writable.
  static const int _lockedByte = 1 << 40;

  @override
  Future<StoreLock> lockFile(
    String path, {
    Duration wait = storeLockWait,
    bool shared = false,
  }) async {
    var created = false;
    Future<StoreLock?> tryOpenAndLock() async {
      final RandomAccessFile handle;
      try {
        handle = await File(path).open(mode: FileMode.append);
      } on FileSystemException catch (error, stack) {
        if (created) Error.throwWithStackTrace(error, stack);
        created = true;
        await createLockFile(path);
        return tryOpenAndLock();
      }
      try {
        await handle.lock(
          shared ? FileLock.shared : FileLock.exclusive,
          _lockedByte,
          _lockedByte + 1,
        );
      } on FileSystemException catch (error, stack) {
        await handle.close();
        if (error.osError?.errorCode == lockViolation) return null;
        Error.throwWithStackTrace(error, stack);
      }
      return _WindowsLock(handle);
    }

    return retryLock(path, wait, tryOpenAndLock);
  }

  Future<bool> _isThere(Future<bool> Function() ask) async {
    try {
      return await ask();
    } on FileSystemException catch (error, stack) {
      if (win32NamesNothing.contains(error.osError?.errorCode)) return false;
      Error.throwWithStackTrace(error, stack);
    }
  }

  @override
  Future<bool> fileExists(String path) =>
      _isThere(() => super.fileExists(path));

  @override
  Future<bool> folderExists(String path) =>
      _isThere(() => super.folderExists(path));

  /// Windows names a folder whose listing failed with a `\*` at its end: the
  /// folder itself is what the question of "gone" is asked of.
  @override
  String folderOfListingError(String errorPath) {
    final folder = errorPath.endsWith(r'\*')
        ? errorPath.substring(0, errorPath.length - 2)
        : errorPath;
    return baseForm(folder, windows: true, cwd: Directory.current.path);
  }

  /// A listing is always asked in the `\\?\` form (see [listingPath]), and each
  /// entry comes back in cellar's form (see [listedForm]).
  @override
  Stream<FolderEntry> listFolder(String path, {required bool recursive}) =>
      super
          .listFolder(listingPath(path), recursive: recursive)
          .map(
            (entry) => FolderEntry(
              path: listedForm(entry.path, path),
              isFile: entry.isFile,
            ),
          );

  /// The name a delete renames [filePath] to before it removes it: in the same
  /// folder, the tombstone marker and a random stamp, so no clock can repeat a
  /// name. The file's own name is left out, so a long name still fits.
  String tombstonePath(String filePath) {
    final stamp = randomHex16();
    final folder = filePath.substring(0, filePath.lastIndexOf('/') + 1);
    return '$folder$tombstoneSuffix$stamp';
  }

  // Every cellar read opens through [Win32Calls.openRead], so a cellar writer
  // can replace the name while the read is in progress. A handle from another
  // program that does not share delete access still uses [retryWhileShared].

  @override
  Future<Uint8List> readFile(String path) =>
      retryWhileShared(() => _calls.readBytes(path));

  @override
  Future<Uint8List> readFilePrefix(String path, {required int max}) =>
      retryWhileShared(() => _calls.readBytes(path, length: max));

  @override
  Stream<List<int>> openRead(String path) => _calls.openRead(path);

  @override
  Future<Uint8List> readFileRange(
    String path, {
    required int start,
    required int length,
  }) => retryWhileShared(
    () => _calls.readBytes(path, start: start, length: length),
  );

  // A delete and a rename over a file are refused while another handle has
  // the file without delete sharing, which is every handle `dart:io` opens:
  // a read of another process, a virus scanner. Windows answers that with a
  // sharing violation, or with access denied. Each is tried again for as
  // long as [retryWhileShared] waits, and a delete is tried again on both
  // codes, as a rename over a file is.

  @override
  Future<void> deleteFile(String path) => retryWhileShared(
    () => _deleteFileOnce(path),
    codes: const {windowsSharingViolation, windowsAccessDenied},
  );

  Future<void> _deleteFileOnce(String path) async {
    final file = File(path);
    if (!await file.exists()) return;
    // Rename to tombstone (allowed even with open handles), then try to
    // delete. If the delete fails (handle held), leave the tombstone
    // for the next sweep.
    final tombstone = File(tombstonePath(path));
    try {
      await file.rename(tombstone.path);
    } on FileSystemException {
      // Even the rename failed: fall back to a direct delete, which may throw.
      try {
        await file.delete();
      } on FileSystemException catch (error, stack) {
        if (await isGoneNow(this, path)) return;
        Error.throwWithStackTrace(error, stack);
      }
      return;
    }
    try {
      await tombstone.delete();
    } on FileSystemException {
      // Held — the next sweep will retry.
    }
  }

  @override
  Future<void> renameOver(String fromPath, String toPath) => retryWhileShared(
    () => _renameOverOnce(fromPath, toPath),
    codes: const {windowsSharingViolation, windowsAccessDenied},
  );

  Future<void> _renameOverOnce(String fromPath, String toPath) async {
    // POSIX semantics replace the destination in one step, so its name is
    // never absent. The SDK path is only for volumes that refuse the POSIX
    // flag.
    if (await _calls.replaceWithPosixSemantics(fromPath, toPath)) {
      return;
    }
    try {
      await File(fromPath).rename(toPath);
    } on FileSystemException catch (error, stack) {
      final code = error.osError?.errorCode;
      if (code != windowsAccessDenied && code != windowsSharingViolation) {
        Error.throwWithStackTrace(error, stack);
      }
      Error.throwWithStackTrace(error, stack);
    }
  }

  /// The system's error code is not read: by the time a second call could
  /// ask for it the runtime may have replaced it. Whether the source is
  /// there tells the one failure a caller treats differently.
  @override
  Future<void> hardLink(String existingPath, String linkPath) async {
    final made = await _calls.createHardLink(existingPath, linkPath);
    if (made) return;
    if (!await File(existingPath).exists()) {
      throw PathNotFoundException(
        existingPath,
        const OSError('CreateHardLinkW failed'),
        'link failed',
      );
    }
    throw FileSystemException(
      'link failed',
      linkPath,
      const OSError('CreateHardLinkW failed'),
    );
  }

  @override
  Future<void> flush({
    required List<String> files,
    required List<String> folders,
    required Durability level,
  }) async {
    // Every file but the last writes its cache without a device sync; the
    // last file's FlushFileBuffers flushes the device once for the whole call.
    for (var i = 0; i < files.length; i++) {
      final path = files[i];
      if (i == files.length - 1) {
        await _calls.flushSync(path);
      } else {
        await _calls.flushNoSync(path);
      }
    }
  }
}

final class _WindowsLock implements StoreLock {
  _WindowsLock(this._handle);

  final RandomAccessFile _handle;
  bool _released = false;

  @override
  Future<void> release() async {
    if (_released) return;
    _released = true;
    try {
      await _handle.unlock(
        WindowsFileSystemOs._lockedByte,
        WindowsFileSystemOs._lockedByte + 1,
      );
    } finally {
      await _handle.close();
    }
  }
}
