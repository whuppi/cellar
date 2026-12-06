/// Windows quirk: files can't be deleted (or replaced by a rename) while a
/// handle is open — `ERROR_SHARING_VIOLATION`, where POSIX would
/// succeed. Deletes rename to a tombstone first, then reap; leftovers are
/// swept later. The rename to a tombstone is allowed only while every open
/// handle shares delete access, and a handle `dart:io` opens does not: a
/// file that a `dart:io` handle holds refuses the tombstone too, so each
/// delete and rename is tried again for a bounded time ([retryWhileShared]),
/// and a handle held longer than that fails the change.
///
/// Flushing: a file's data is flushed through `dart:io` (the SDK calls
/// `FlushFileBuffers`). A folder flush is a no-op: the SDK renames with
/// `MOVEFILE_WRITE_THROUGH`, so a rename has reached the disk when it
/// returns, and a delete is a rename to a tombstone first.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/core/durability.dart';
import 'package:cellar/src/core/key_validation.dart' as keys;

/// `ERROR_SHARING_VIOLATION`, "The process cannot access the file because
/// it is being used by another process." (Win32 system error code 32, 0x20,
/// in `winerror.h`).
const int windowsSharingViolation = 32;

/// Runs [open], and runs it again while it fails with a sharing violation.
///
/// Windows refuses to open a file for the instant another handle has it
/// without sharing: a commit of another process that is replacing the file, a
/// virus scanner. The refusal says nothing about the file, so the open is
/// tried again after a pause that grows from one millisecond to twenty. After
/// [wait] the last refusal is rethrown. Every other error is thrown at once.
Future<T> retryWhileShared<T>(
  Future<T> Function() open, {
  Duration wait = const Duration(seconds: 1),
}) async {
  const longest = Duration(milliseconds: 20);
  final clock = Stopwatch()..start();
  var pause = const Duration(milliseconds: 1);
  while (true) {
    try {
      return await open();
    } on FileSystemException catch (error) {
      if (error.osError?.errorCode != windowsSharingViolation ||
          clock.elapsed >= wait) {
        rethrow;
      }
    }
    await Future<void>.delayed(pause);
    pause = pause * 2 > longest ? longest : pause * 2;
  }
}

/// See library doc — the delete/rename overrides.
class WindowsFileSystemOs extends DefaultFileSystemOs {
  /// Marker injected into a tombstoned file's name, followed by a
  /// microsecond timestamp so leftovers never collide with each other.
  /// A write refuses a key with a segment that contains it, so tombstones
  /// can't collide with objects written by this version.
  static const String tombstoneSuffix = keys.tombstoneSuffix;

  /// `ERROR_DISK_FULL`, "There is not enough space on the disk." (Win32
  /// system error code 112, 0x70, in `winerror.h`).
  static const int diskFull = 112;

  /// `ERROR_HANDLE_DISK_FULL`, "The disk is full." (Win32 system error code
  /// 39, 0x27, in `winerror.h`).
  static const int handleDiskFull = 39;

  @override
  bool isStoreFull(FileSystemException error) {
    final code = error.osError?.errorCode;
    return code == diskFull || code == handleDiskFull;
  }

  /// `ERROR_ACCESS_DENIED`, "Access is denied." (Win32 system error code 5,
  /// 0x5, in `winerror.h`): what a rename of a folder answers while a file in
  /// it is open without delete sharing, which is every handle `dart:io` opens.
  static const int accessDenied = 5;

  /// `ERROR_NOT_SAME_DEVICE`, "The system cannot move the file to a different
  /// disk drive." (Win32 system error code 17, 0x11, in `winerror.h`).
  static const int notSameDevice = 17;

  /// A folder rename that an open file blocks answers a sharing violation or
  /// access denied. Access denied is also what a permission failure answers,
  /// and the two cannot be told apart from the error: both leave the folder
  /// where it was, which is what `VolumeInUseError` promises.
  @override
  bool isFolderInUse(FileSystemException error) {
    final code = error.osError?.errorCode;
    return code == windowsSharingViolation || code == accessDenied;
  }

  @override
  bool isCrossDevice(FileSystemException error) =>
      error.osError?.errorCode == notSameDevice;

  /// `ERROR_LOCK_VIOLATION`, "The process cannot access the file because
  /// another process has locked a portion of the file." (Win32 system error
  /// code 33, 0x21, in `winerror.h`).
  static const int lockViolation = 33;

  /// A lock on Windows is mandatory: it refuses a read or a write of the
  /// locked bytes through any other handle. The lock is taken on one byte far
  /// beyond the content of a lock file, so the file stays readable and
  /// writable.
  static const int _lockedByte = 1 << 40;

  @override
  Future<StoreLock> lockFile(
    String path, {
    Duration wait = storeLockWait,
  }) async {
    var created = false;
    return retryLock(path, wait, () async {
      final RandomAccessFile handle;
      try {
        handle = await File(path).open(mode: FileMode.append);
      } on FileSystemException {
        if (created) rethrow;
        created = true;
        await createLockFile(path);
        return null;
      }
      try {
        await handle.lock(FileLock.exclusive, _lockedByte, _lockedByte + 1);
      } on FileSystemException catch (error) {
        await handle.close();
        if (error.osError?.errorCode == lockViolation) return null;
        rethrow;
      }
      return _WindowsLock(handle);
    });
  }

  String _tombstonePath(String filePath) {
    final stamp = DateTime.now().microsecondsSinceEpoch.toRadixString(16);
    return '$filePath$tombstoneSuffix$stamp';
  }

  // A read opens the file, and another process that commits the same key
  // has it without sharing for an instant: the open is tried again. A
  // streamed read opens on its first listen inside `dart:io` and is not
  // tried again.

  @override
  Future<Uint8List> readFile(String path) =>
      retryWhileShared(() => super.readFile(path));

  @override
  Future<Uint8List> readFileRange(
    String path, {
    required int start,
    required int length,
  }) => retryWhileShared(
    () => super.readFileRange(path, start: start, length: length),
  );

  // A delete and a rename over a file are refused while another handle has
  // the file without delete sharing, which is every handle `dart:io` opens:
  // a read of another process, a virus scanner. Each is tried again for as
  // long as [retryWhileShared] waits.

  @override
  Future<void> deleteFile(String path) =>
      retryWhileShared(() => _deleteFileOnce(path));

  Future<void> _deleteFileOnce(String path) async {
    final file = File(path);
    if (!await file.exists()) return;
    // Rename to tombstone (allowed even with open handles), then try to
    // delete. If the delete fails (handle held), leave the tombstone
    // for the next sweep.
    final tombstone = File(_tombstonePath(path));
    try {
      await file.rename(tombstone.path);
    } on FileSystemException {
      // Even the rename failed — fall back to direct delete (may throw).
      await file.delete();
      return;
    }
    try {
      await tombstone.delete();
    } on FileSystemException {
      // Held — the next sweep will retry.
    }
  }

  @override
  Future<void> renameOver(String fromPath, String toPath) =>
      retryWhileShared(() => _renameOverOnce(fromPath, toPath));

  Future<void> _renameOverOnce(String fromPath, String toPath) async {
    // The SDK renames with MOVEFILE_REPLACE_EXISTING, so an existing
    // destination is replaced in one step and the key is never absent.
    // That fails while another handle holds the destination open without
    // delete sharing; then the destination is tombstoned (rename is
    // allowed with open handles) and the source takes its place.
    try {
      await File(fromPath).rename(toPath);
      return;
    } on FileSystemException {
      // Fall through to the two-step replace.
    }
    await _deleteFileOnce(toPath);
    await File(fromPath).rename(toPath);
  }

  @override
  Future<void> flush({
    required List<String> files,
    required List<String> folders,
    required Durability level,
  }) async {
    for (final path in files) {
      // Opening for append creates a missing file; a flush must not.
      if (!await File(path).exists()) {
        throw FileSystemException('flush failed: no such file', path);
      }
      final handle = await File(path).open(mode: FileMode.append);
      try {
        await handle.flush();
      } finally {
        await handle.close();
      }
    }
  }

  @override
  Future<void> sweepTombstones(String baseDir) async {
    final root = Directory(baseDir);
    if (!await root.exists()) return;
    await for (final entity in root.list(recursive: true, followLinks: false)) {
      if (entity is! File) continue;
      if (!entity.path.contains(tombstoneSuffix)) continue;
      try {
        await entity.delete();
      } on FileSystemException {
        // Still held by something. Try again next sweep.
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
