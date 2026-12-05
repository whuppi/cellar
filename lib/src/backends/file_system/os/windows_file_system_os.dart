/// Windows quirk: files can't be deleted (or replaced by a rename) while a
/// handle is open — `ERROR_SHARING_VIOLATION`, where POSIX would
/// succeed. Deletes rename to a tombstone first (rename-with-open-
/// handles IS allowed), then reap; leftovers are swept later.
///
/// Flushing: a file's data is flushed through `dart:io` (the SDK calls
/// `FlushFileBuffers`). A folder flush is a no-op: the SDK renames with
/// `MOVEFILE_WRITE_THROUGH`, so a rename has reached the disk when it
/// returns, and a delete is a rename to a tombstone first.
library;

import 'dart:io';

import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/core/durability.dart';
import 'package:cellar/src/core/key_validation.dart' as keys;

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

  @override
  Future<void> deleteFile(String path) async {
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
  Future<void> renameOver(String fromPath, String toPath) async {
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
    await deleteFile(toPath);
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
