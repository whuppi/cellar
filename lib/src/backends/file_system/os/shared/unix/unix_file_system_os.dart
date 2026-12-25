import 'dart:io';

import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/helper_isolate.dart' as io;
import 'package:cellar/src/backends/file_system/os/shared/dart_io/dart_io_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/shared/unix/unix_flock.dart';
import 'package:cellar/src/backends/file_system/os/shared/unix/unix_link.dart';
import 'package:cellar/src/backends/file_system/os/shared/unix/unix_numbers.dart';
import 'package:cellar/src/backends/file_system/os/shared/unix/unix_sync.dart';
import 'package:cellar/src/backends/file_system/os/store_lock.dart';
import 'package:cellar/src/contract/durability.dart';

/// The POSIX file operations: `flock` locks, hard links, a held descriptor and
/// `fsync`. Each POSIX system's class extends this one and answers what
/// differs: its [numbers], whether a held file has a path ([holdOpen]) and
/// whether the system may delete its cache root file by file. A system cellar
/// does not claim gets no file system at all (`currentFileSystemOs`).
abstract class UnixFileSystemOs extends DartIoFileSystemOs {
  /// Creates a POSIX port using [helperIsolate] for synchronous native calls.
  UnixFileSystemOs({io.HelperIsolate? helperIsolate})
    : _helperIsolate = helperIsolate ?? io.helperIsolate;

  final io.HelperIsolate _helperIsolate;

  /// The native-I/O seam used by platform subclasses.
  io.HelperIsolate get helperIsolatePort => _helperIsolate;

  /// The numbers and the error-number reader of this system.
  UnixNumbers get numbers;

  bool _locksSupported = true;

  @override
  bool get lockSupported => _locksSupported;

  @override
  bool isStoreFull(FileSystemException error) {
    final code = error.osError?.errorCode;
    return code == numbers.noSpace || code == numbers.overQuota;
  }

  @override
  bool isReadOnlyVolume(FileSystemException error) =>
      error.osError?.errorCode == readOnlyFileSystem;

  @override
  bool isFlushRefusal(FileSystemException error) =>
      numbers.flushRefusals.contains(error.osError?.errorCode);

  @override
  bool isCrossDevice(FileSystemException error) =>
      error.osError?.errorCode == crossDevice;

  /// The native calls report a missing file by its number, without the
  /// `dart:io` type.
  @override
  bool isAbsent(FileSystemException error) =>
      super.isAbsent(error) || error.osError?.errorCode == noSuchFile;

  @override
  bool isPathTooLong(FileSystemException error) =>
      error.osError?.errorCode == numbers.pathTooLong;

  @override
  Future<StoreLock> lockFile(
    String path, {
    Duration wait = storeLockWait,
    bool shared = false,
  }) async {
    // The file is opened first. A file that is not there is created through
    // `dart:io` and opened once more: `open` is variadic in C, and the lock
    // call opens the existing file with two arguments.
    if (!_locksSupported) {
      await createLockFile(path);
      return const NoStoreLock();
    }
    final tables = numbers;
    var created = false;
    try {
      return await retryLock(path, wait, () async {
        try {
          return tryFlock(path, tables, shared: shared);
        } on LockOpenFailed catch (failed) {
          if (created) throw failed.error;
          created = true;
          await createLockFile(path);
          return tryFlock(path, tables, shared: shared);
        }
      });
    } on LockOpenFailed catch (failed) {
      throw failed.error;
    } on LockUnsupported {
      _locksSupported = false;
      return const NoStoreLock();
    }
  }

  /// The lock of the file at [path], asked once and with no file made; null
  /// when it is held or the file cannot be opened. Throws [LockUnsupported]
  /// where the system has no file locks.
  StoreLock? _lockIfFree(String path) {
    if (!_locksSupported) throw const LockUnsupported();
    try {
      return tryFlock(path, numbers);
    } on LockOpenFailed {
      return null;
    } on LockUnsupported {
      _locksSupported = false;
      rethrow;
    }
  }

  @override
  Future<bool?> isLockFree(String path) async {
    final StoreLock? lock;
    try {
      lock = _lockIfFree(path);
    } on LockUnsupported {
      return null;
    } on FileSystemException {
      return false;
    }
    await lock?.release();
    return lock != null;
  }

  @override
  Future<bool> deleteFreeLock(String path) async {
    final StoreLock? lock;
    try {
      lock = _lockIfFree(path);
    } on LockUnsupported {
      await deleteFile(path);
      return true;
    }
    if (lock == null) return false;
    try {
      await deleteFile(path);
    } finally {
      await lock.release();
    }
    return true;
  }

  @override
  Future<void> hardLink(String existingPath, String linkPath) {
    final errno = numbers.errno;
    return linkPosix(
      existingPath,
      linkPath,
      errno: errno,
      helperIsolate: _helperIsolate,
    );
  }

  @override
  Future<HeldFile?> holdOpen(String path);

  @override
  Future<void> flush({
    required List<String> files,
    required List<String> folders,
    required Durability level,
  }) {
    // Linux and Android have one flush, `fsync`, for both levels.
    final errno = numbers.errno;
    return flushPosix(
      files: files,
      folders: folders,
      how: UnixSync.fsync,
      errno: errno,
      syncPath: (path, _) => fsyncPath(path, errno),
      helperIsolate: _helperIsolate,
    );
  }
}
