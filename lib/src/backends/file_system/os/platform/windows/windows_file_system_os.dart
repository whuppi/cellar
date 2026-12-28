/// Windows quirk: a file another program holds without delete sharing refuses
/// an open, a rename over it and a delete. Every native open shares delete
/// access and waits for [win32OpenRefusals] (a sharing violation, a locked
/// range, a file in the middle of being deleted). A rename and a delete wait
/// for [win32ChangeRefusals], which adds access denied: a holder of the target
/// answers that, and it cannot be told from a permission failure. A wait lasts
/// [WindowsFileSystemOs.refusalWait], and a refusal that outlasts it is thrown
/// with the system's code.
///
/// A rename over a file replaces it in one step, so its name is never absent:
/// a rename with POSIX semantics ([Win32Calls.replaceWithPosixSemantics]) first,
/// and the SDK's rename only for the codes that say the volume does not take
/// that flag: 87, 50 and 1.
///
/// Deletes rename to a tombstone first, then reap; leftovers are swept later.
/// The tombstone rename is allowed while every open handle shares delete
/// access, and a handle `dart:io` opens does not, so a file that a `dart:io`
/// handle holds refuses the tombstone too.
///
/// Flushing: a file's data is written from the cache by `NtFlushBuffersFileEx`
/// with `FLUSH_FLAGS_NO_SYNC`, and the device is flushed once per call by a
/// normal `NtFlushBuffersFileEx` on the last file the call names. A folder
/// flush is a no-op, since each rename is put on the disk by itself: the POSIX
/// rename by a normal flush of the renamed file, whose failure fails the
/// rename, and the SDK's by `MOVEFILE_WRITE_THROUGH`. A delete is an SDK rename
/// to a tombstone first; where the system refuses that rename, it is a delete in
/// place through a written-through handle
/// ([Win32Calls.deleteWithPosixSemantics]), and only on a volume that does not
/// take that call a plain delete, which nothing puts on the disk.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:cellar/src/backends/file_system/file_system_paths.dart'
    show baseForm, parentOf;
import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/platform/windows/retry_while_shared.dart';
import 'package:cellar/src/backends/file_system/os/platform/windows/win32_calls.dart';
import 'package:cellar/src/backends/file_system/os/platform/windows/win32_numbers.dart';
import 'package:cellar/src/backends/file_system/os/platform/windows/windows_separators.dart';
import 'package:cellar/src/backends/file_system/os/shared/dart_io/dart_io_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/shared/dart_io/no_backup_exclusion.dart';
import 'package:cellar/src/backends/file_system/os/store_lock.dart';
import 'package:cellar/src/contract/durability.dart';
import 'package:cellar/src/foundation/crc32.dart';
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

/// What gives an entry of a listing of [asked], which comes back in the form
/// [listingPath] makes, in cellar's form. The folder's own path is resolved once,
/// for however many names. The answer throws a [StateError] for an entry that is
/// not below [asked]: the system answered for another folder.
String Function(String listed) listedFormsOf(String asked) {
  final prefix = listingPath(asked).replaceAll('/', r'\');
  final stem = prefix.endsWith(r'\') ? prefix : '$prefix\\';
  final folder = asked.endsWith('/') ? asked : '$asked/';
  return (listed) {
    final native = listed.replaceAll('/', r'\');
    if (!native.startsWith(stem)) {
      throw StateError('a listing of $asked gives $listed, not below it');
    }
    return '$folder${native.substring(stem.length).replaceAll(r'\', '/')}';
  };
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
  /// elsewhere. [refusalWait] is how long a refusal that waits is tried again
  /// before it is thrown: one second, the default, in a store.
  WindowsFileSystemOs({
    required this._calls,
    this.refusalWait = const Duration(seconds: 1),
  });

  final Win32Calls _calls;

  /// How long a call that another program's refusal stops waits before it
  /// throws the refusal.
  final Duration refusalWait;

  /// Set once Windows refuses the POSIX rename with a code that says the
  /// volume does not take it: a rename over then goes through the SDK's rename
  /// for the rest of this port's life.
  bool _posixRenameRefused = false;

  /// Set once Windows refuses the POSIX delete with such a code: a delete in
  /// place is then the SDK's for the rest of this port's life.
  bool _posixDeleteRefused = false;

  /// What the name of a tombstone begins with; random hex follows, so two
  /// leftovers never have one name. A write refuses a key with a segment that
  /// contains it, so a tombstone never collides with an object.
  static const String tombstoneSuffix = keys.tombstoneSuffix;

  @override
  String systemPath(String path) => windowsSeparators(path);

  /// Windows documents no CRC-32 of its own for a program to call.
  @override
  SystemCrc32? get systemCrc32 => null;

  @override
  Uri fileUri(String path) => Uri.file(systemPath(path), windows: true);

  @override
  bool get dropsTrailingDots => true;

  @override
  bool get olderWriteDeletedFirst => true;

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

  /// A rename is made with `MOVEFILE_WRITE_THROUGH`: it returns once the file is
  /// moved on the disk.
  @override
  Future<bool> keepsOrder(String first, {required String? then}) async => true;

  /// Windows says a missing file as file-not-found and a missing folder as
  /// path-not-found, with or without the `dart:io` type.
  @override
  bool isAbsent(FileSystemException error) {
    final code = error.osError?.errorCode;
    return error is PathNotFoundException || code == 2 || code == 3;
  }

  /// The numbers alone decide: the SDK also gives [PathNotFoundException] to a
  /// name that Windows refuses (123, 161) and to one that is too long (206).
  @override
  bool isFolderGone(FileSystemException error) {
    final code = error.osError?.errorCode;
    return code == 2 || code == 3;
  }

  /// Access denied. Measured on Windows 11 (build 26100) with NTFS, no page says
  /// it: a rename into a folder that another process is removing answers it for
  /// about a third of the time, a folder made in one rarely, and path-not-found
  /// else; the folder is then gone.
  @override
  bool mayBeFolderGoing(FileSystemException error) =>
      error.osError?.errorCode == windowsAccessDenied;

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

  @override
  Future<bool?> isLockFree(String path) async {
    if (!await fileExists(path)) return false;
    try {
      await (await lockFile(path, wait: Duration.zero)).release();
      return true;
    } on FileSystemException {
      return false;
    }
  }

  /// A file whose lock handle is open refuses the delete, this instance's own
  /// included, so the lock is let go first; an instance that takes it in
  /// between has the file open, and the delete is refused.
  @override
  Future<bool> deleteFreeLock(String path) async {
    if (await isLockFree(path) != true) return false;
    await deleteFile(path);
    return true;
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
  Future<bool> folderExists(String path) async {
    try {
      return await _isThere(() => super.folderExists(path));
    } on FileSystemException catch (error, stack) {
      if (error.osError?.errorCode == windowsAccessDenied &&
          await _isDeletePending(path)) {
        return false;
      }
      Error.throwWithStackTrace(error, stack);
    }
  }

  /// Whether [path] is deleted and only keeps its name until the last handle of
  /// another program is closed. Win32 answers access denied for it, as for a
  /// path this process may not use; the status of an NT open tells the two apart
  /// (`STATUS_DELETE_PENDING`).
  Future<bool> _isDeletePending(String path) async {
    try {
      await _calls.readBytes(path, length: 0);
      return false;
    } on FileSystemException catch (error) {
      return error.osError?.errorCode == windowsDeletePending;
    }
  }

  /// A folder on the way that is marked for deletion is waited for: until it is
  /// gone, no folder can be made in it or in its place.
  @override
  Future<List<String>> createFolder(String path) => retryWhilePending(
    () => super.createFolder(path),
    code: windowsAccessDenied,
    isPending: () async {
      for (var level = path; ; level = parentOf(level)) {
        if (await _isDeletePending(level)) return true;
        if (!level.contains('/') || level == parentOf(level)) return false;
      }
    },
    wait: refusalWait,
  );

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
  /// entry comes back in cellar's form (see [listedFormsOf]).
  @override
  Stream<FolderEntry> listFolder(String path, {required bool recursive}) {
    final form = listedFormsOf(path);
    return super
        .listFolder(listingPath(path), recursive: recursive)
        .map(
          (entry) => FolderEntry(path: form(entry.path), isFile: entry.isFile),
        );
  }

  @override
  Stream<String> linksUnder(String path) =>
      super.linksUnder(listingPath(path)).map(listedFormsOf(path));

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
  Future<Uint8List> readFile(String path) => retryWhileShared(
    () => _calls.readBytes(path),
    codes: win32OpenRefusals,
    wait: refusalWait,
  );

  @override
  Future<Uint8List> readFilePrefix(String path, {required int max}) =>
      retryWhileShared(
        () => _calls.readBytes(path, length: max),
        codes: win32OpenRefusals,
        wait: refusalWait,
      );

  @override
  Stream<List<int>> openRead(String path) => _calls.openRead(path);

  @override
  Future<Uint8List> readFileRange(
    String path, {
    required int start,
    required int length,
  }) => retryWhileShared(
    () => _calls.readBytes(path, start: start, length: length),
    codes: win32OpenRefusals,
    wait: refusalWait,
  );

  // A delete and a rename over a file are refused while another handle has
  // the file without delete sharing, which is every handle `dart:io` opens:
  // a read of another process, a virus scanner. Access denied is what a
  // holder of the target answers too, and it cannot be told from a permission
  // failure, so a rename and a delete wait for it: [win32ChangeRefusals].

  @override
  Future<void> deleteFile(String path) => retryWhileShared(
    () => _deleteFileOnce(path),
    codes: win32ChangeRefusals,
    wait: refusalWait,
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
      // The folder takes no new name: a full disk whose index cannot grow, or
      // a right to delete without the right to add. The file is deleted in
      // place, which may throw.
      try {
        await _deleteInPlace(path);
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

  Future<void> _deleteInPlace(String path) async {
    if (!_posixDeleteRefused) {
      try {
        await _calls.deleteWithPosixSemantics(path);
        return;
      } on FileSystemException catch (error, stack) {
        if (!_posixRefusals.contains(error.osError?.errorCode)) {
          Error.throwWithStackTrace(error, stack);
        }
        _posixDeleteRefused = true;
      }
    }
    await File(path).delete();
  }

  /// A name that a deleted folder still keeps is waited for: Windows says of it
  /// that it is a folder.
  @override
  Future<void> renameOver(String fromPath, String toPath) => retryWhilePending(
    () => retryWhileShared(
      () => _renameOverOnce(fromPath, toPath),
      codes: win32ChangeRefusals,
      wait: refusalWait,
    ),
    code: windowsDirectoryNotSupported,
    isPending: () => _isDeletePending(toPath),
    wait: refusalWait,
  );

  /// POSIX semantics replace the destination in one step, so its name is never
  /// absent. The SDK's rename answers only for a volume that refuses that flag:
  /// a refusal with 87, 50 or 1 says so, and the SDK's rename is used from then
  /// on. Any other refusal is thrown to [retryWhileShared].
  Future<void> _renameOverOnce(String fromPath, String toPath) async {
    if (!_posixRenameRefused) {
      try {
        await _calls.replaceWithPosixSemantics(fromPath, toPath);
        return;
      } on FileSystemException catch (error, stack) {
        if (error is RenameNotFlushed ||
            !_posixRefusals.contains(error.osError?.errorCode)) {
          Error.throwWithStackTrace(error, stack);
        }
        _posixRenameRefused = true;
      }
    }
    await File(fromPath).rename(toPath);
  }

  /// The codes that say a volume does not take the POSIX flag of a rename or a
  /// delete.
  static const Set<int> _posixRefusals = {
    winErrorInvalidParameter,
    winErrorNotSupported,
    winErrorInvalidFunction,
  };

  /// The link's refusals come from the native call with the system's code; a
  /// sharing violation, a locked range or a file being deleted waits.
  @override
  Future<void> hardLink(String existingPath, String linkPath) =>
      retryWhileShared(
        () => _calls.createHardLink(existingPath, linkPath),
        codes: win32OpenRefusals,
        wait: refusalWait,
      );

  @override
  Future<void> flush({
    required List<String> files,
    required List<String> folders,
    required Durability level,
  }) async {
    // Every file but the last writes its cache without a device sync; the
    // last file's flush of the device covers the whole call. Each is tried
    // again while another program holds the file.
    for (var i = 0; i < files.length; i++) {
      final path = files[i];
      if (i == files.length - 1) {
        await retryWhileShared(
          () => _calls.flushSync(path),
          codes: win32OpenRefusals,
          wait: refusalWait,
        );
      } else {
        await retryWhileShared(
          () => _calls.flushNoSync(path),
          codes: win32OpenRefusals,
          wait: refusalWait,
        );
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
