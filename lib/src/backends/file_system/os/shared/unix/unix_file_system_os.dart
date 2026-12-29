import 'dart:io';

import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/helper_isolate.dart' as io;
import 'package:cellar/src/backends/file_system/os/lock_file.dart';
import 'package:cellar/src/backends/file_system/os/shared/dart_io/dart_io_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/shared/unix/unix_flock.dart';
import 'package:cellar/src/backends/file_system/os/shared/unix/unix_link.dart';
import 'package:cellar/src/backends/file_system/os/shared/unix/unix_numbers.dart';
import 'package:cellar/src/backends/file_system/os/shared/unix/unix_sync.dart';
import 'package:cellar/src/backends/file_system/os/store_lock.dart';
import 'package:cellar/src/contract/durability.dart';
import 'package:cellar/src/foundation/clock.dart';
import 'package:meta/meta.dart';

/// The POSIX file operations: `flock` locks, hard links, a held descriptor and
/// `fsync`. Each POSIX system's class extends this one and answers what
/// differs: its [numbers], whether a held file has a path ([holdOpen]) and
/// whether the system may delete its cache root file by file. A system cellar
/// does not claim gets no file system at all (`currentFileSystemOs`).
abstract class UnixFileSystemOs extends DartIoFileSystemOs {
  /// Creates a POSIX port using [helperIsolate] for synchronous native calls.
  UnixFileSystemOs({io.HelperIsolate? helperIsolate, super.longCalls})
    : _helperIsolate = helperIsolate ?? io.helperIsolate;

  final io.HelperIsolate _helperIsolate;

  /// The native-I/O seam used by platform subclasses.
  io.HelperIsolate get helperIsolatePort => _helperIsolate;

  /// The numbers and the error-number reader of this system.
  UnixNumbers get numbers;

  bool _locksSupported = true;

  /// Whether this port has been answered as a system with file locks answers:
  /// a lock was granted, or held by another. From then on no failure of a lock
  /// is read as "no locks here".
  bool _lockAnswered = false;

  /// How long a first lock is asked for again while the system says it has no
  /// lock record: only when every answer of that time says so does the
  /// filesystem count as one without file locks.
  static const Duration noLockPatience = Duration(seconds: 1);

  /// One lock call, see [tryFlock]. A test's port answers its own.
  @visibleForOverriding
  StoreLock? askLock(String path, {required bool shared}) =>
      tryFlock(path, numbers, shared: shared);

  /// Asks for the lock at [path], see [_answered].
  Future<StoreLock?> _answeredLock(String path, {bool shared = false}) =>
      _answered(() => askLock(path, shared: shared));

  /// Makes the lock call [ask] until the system answers whether the lock is
  /// granted or held (null). Throws [LockUnsupported] when the filesystem has no
  /// file locks, [LockOpenFailed] when the file cannot be opened, and the
  /// system's error for a failure that says nothing of the kind.
  Future<StoreLock?> _answered(StoreLock? Function() ask) async {
    final started = systemClock.monotonic();
    while (true) {
      try {
        final lock = ask();
        _lockAnswered = true;
        return lock;
      } on LockUnsupported catch (failed, stack) {
        if (_lockAnswered) throw failed.error;
        Error.throwWithStackTrace(failed, stack);
      } on NoLockRecord catch (failed) {
        if (_lockAnswered) throw failed.error;
        if (systemClock.monotonic() - started >= noLockPatience) {
          throw LockUnsupported(failed.error);
        }
      }
      await Future<void>.delayed(const Duration(milliseconds: 5));
      // Another call of this instance may have settled it meanwhile.
      if (!_locksSupported) return NoStoreLock();
    }
  }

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
  bool isFolderGone(FileSystemException error) =>
      error.osError?.errorCode == noSuchFile;

  @override
  bool mayBeFolderGoing(FileSystemException error) =>
      numbers.folderGoing.contains(error.osError?.errorCode);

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
      return NoStoreLock();
    }
    var created = false;
    try {
      return await retryLock(path, wait, () async {
        try {
          return await _answeredLock(path, shared: shared);
        } on LockOpenFailed catch (failed) {
          if (created) throw failed.error;
          created = true;
          await createLockFile(path);
          return _answeredLock(path, shared: shared);
        }
      });
    } on LockOpenFailed catch (failed) {
      throw failed.error;
    } on LockUnsupported {
      _locksSupported = false;
      return NoStoreLock();
    }
  }

  /// A path that names the file open as [descriptor] in this process, whatever
  /// became of the name it was opened by; empty when the file has no name any
  /// more, and null when the system does not say. It may throw a
  /// [FileSystemException], which says as little as null.
  Future<String?> pathOfDescriptor(int descriptor);

  /// Opens a lock file that stays open, see [openLockFile]. A test's port opens
  /// its own.
  @visibleForOverriding
  FlockFile openFlockFile(String path) => FlockFile.open(path, numbers);

  @override
  LockFile openLockFile(String path) => StandingLockFile(
    path,
    open: () async {
      try {
        return _UnixLockFile(this, path, openFlockFile(path));
      } on LockOpenFailed {
        await createLockFile(path);
      }
      try {
        return _UnixLockFile(this, path, openFlockFile(path));
      } on LockOpenFailed catch (failed) {
        throw failed.error;
      }
    },
    lockAnew: ({required wait, required shared}) =>
        lockFile(path, wait: wait, shared: shared),
  );

  /// The lock of the file at [path], asked once and with no file made; null
  /// when it is held or the file cannot be opened, and a [NoStoreLock] where
  /// the system has no file locks.
  Future<StoreLock?> _lockIfFree(String path) async {
    if (!_locksSupported) return NoStoreLock();
    try {
      return await _answeredLock(path);
    } on LockOpenFailed {
      return null;
    } on LockUnsupported {
      _locksSupported = false;
      return NoStoreLock();
    }
  }

  @override
  Future<bool?> isLockFree(String path) async {
    final StoreLock? lock;
    try {
      lock = await _lockIfFree(path);
    } on FileSystemException {
      return false;
    }
    await lock?.release();
    return _locksSupported ? lock != null : null;
  }

  @override
  Future<bool> deleteFreeLock(String path) async {
    final lock = await _lockIfFree(path);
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

final class _UnixLockFile implements OpenLockFile {
  _UnixLockFile(this._os, this._path, this._file);

  final UnixFileSystemOs _os;
  final String _path;
  final FlockFile _file;

  @override
  Future<StoreLock?> tryLock({required bool shared}) async {
    if (!_os._locksSupported) return NoStoreLock();
    try {
      return await _os._answered(() => _file.ask(shared: shared));
    } on LockUnsupported {
      _os._locksSupported = false;
      return NoStoreLock();
    }
  }

  /// Asked twice when the first look has no answer: a file that is made or
  /// deleted between its steps leaves it without one.
  @override
  Future<bool?> isAtItsPath() async => await _look() ?? await _look();

  /// The question is `dart:io`'s, on a thread of its own: a look at a file that
  /// is being written can wait for the disk.
  Future<bool?> _look() async {
    try {
      final named = await _os.pathOfDescriptor(_file.descriptor);
      if (named == null) return null;
      if (named.isEmpty) return false;
      return await FileSystemEntity.identical(named, _path);
    } on FileSystemException {
      try {
        // One of the two paths leads nowhere. Without a file at the lock's own,
        // the open one is not there.
        return await _os.fileExists(_path) ? null : false;
      } on FileSystemException {
        return null;
      }
    }
  }

  @override
  void close() => _file.close();
}
