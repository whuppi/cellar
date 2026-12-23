import 'dart:io';

import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/helper_isolate.dart' as io;
import 'package:cellar/src/backends/file_system/os/shared/linux_kernel/proc_fd_hold.dart';
import 'package:cellar/src/backends/file_system/os/shared/unix/unix_flock.dart';
import 'package:cellar/src/backends/file_system/os/shared/unix/unix_link.dart';
import 'package:cellar/src/backends/file_system/os/shared/unix/unix_sync.dart';
import 'package:cellar/src/contract/durability.dart';

/// The POSIX file operations: `flock` locks, hard links, a held descriptor and
/// `fsync`. Linux and Android use it as-is; the Apple classes extend it and
/// override the lock numbers and the flush. A system cellar does not claim gets
/// no file system at all (`FileSystemOs.current`).
class PosixFileSystemOs extends DefaultFileSystemOs {
  /// Creates a POSIX port using [nativeIo] for synchronous native calls.
  PosixFileSystemOs({io.NativeIo? nativeIo})
    : _nativeIo = nativeIo ?? io.nativeIo;

  final io.NativeIo _nativeIo;

  /// The native-I/O seam used by platform subclasses.
  io.NativeIo get nativeIoPort => _nativeIo;

  /// The numbers `flock` and `open` use on this OS; Linux's by default.
  PosixLockNumbers get lockNumbers => PosixLockNumbers.linux;

  bool _locksSupported = true;

  @override
  bool get lockSupported => _locksSupported;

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
    var created = false;
    try {
      return await retryLock(path, wait, () async {
        try {
          return tryFlock(path, lockNumbers, shared: shared);
        } on LockOpenFailed catch (failed) {
          if (created) throw failed.error;
          created = true;
          await createLockFile(path);
          return tryFlock(path, lockNumbers, shared: shared);
        }
      });
    } on LockOpenFailed catch (failed) {
      throw failed.error;
    } on LockUnsupported {
      _locksSupported = false;
      return const NoStoreLock();
    }
  }

  @override
  Future<void> hardLink(String existingPath, String linkPath) =>
      linkPosix(existingPath, linkPath, nativeIo: _nativeIo);

  @override
  Future<HeldFile?> holdOpen(String path) async =>
      Platform.isLinux || Platform.isAndroid
      ? holdOpenPosix(path, PosixLockNumbers.linux)
      : null;

  @override
  Future<void> flush({
    required List<String> files,
    required List<String> folders,
    required Durability level,
  }) =>
      // Linux and Android have one flush, `fsync`, for both levels.
      flushPosix(
        files: files,
        folders: folders,
        how: PosixSync.fsync,
        nativeIo: _nativeIo,
      );
}
