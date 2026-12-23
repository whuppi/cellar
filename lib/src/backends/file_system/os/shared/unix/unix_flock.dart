/// The POSIX file lock, through `dart:ffi`: `open`, `flock`, `close`.
///
/// Dart's own `RandomAccessFile.lock` is an `fcntl` record lock on Linux,
/// Android, macOS and iOS. Such a lock belongs to the process, so a second
/// isolate of one process is granted a lock the first holds. `flock` belongs
/// to the open file description: every open of the file excludes every other,
/// in one process or in two, and the kernel drops the lock when its holder
/// dies.
///
/// Every call here asks without waiting (`LOCK_NB`), so none blocks the
/// isolate; the wait is the caller's ([retryLock]).
library;

import 'dart:ffi';
import 'dart:io' show FileSystemException;

import 'package:cellar/src/backends/file_system/os/shared/unix/unix_sync.dart';
import 'package:cellar/src/backends/file_system/os/store_lock.dart';
import 'package:ffi/ffi.dart';

/// The numbers of one family of operating systems that `flock` and `open`
/// need and the C headers define differently.
final class PosixLockNumbers {
  /// The numbers of one family.
  const PosixLockNumbers({
    required this.wouldBlock,
    required this.unsupported,
    required this.closeOnExec,
  });

  /// Linux and Android (`asm-generic/errno*.h`, `asm-generic/fcntl.h`).
  static const PosixLockNumbers linux = PosixLockNumbers(
    wouldBlock: 11, // EWOULDBLOCK, the same number as EAGAIN
    unsupported: {
      37, // ENOLCK
      38, // ENOSYS
      95, // EOPNOTSUPP
    },
    closeOnExec: 0x80000, // O_CLOEXEC
  );

  /// macOS and iOS (xnu `bsd/sys/errno.h` and `bsd/sys/fcntl.h`).
  static const PosixLockNumbers apple = PosixLockNumbers(
    wouldBlock: 35, // EWOULDBLOCK, the same number as EAGAIN
    unsupported: {
      45, // ENOTSUP
      77, // ENOLCK
      78, // ENOSYS
      102, // EOPNOTSUPP
    },
    closeOnExec: 0x1000000, // O_CLOEXEC
  );

  /// The error number of a lock that is held by another.
  final int wouldBlock;

  /// The error numbers that say the filesystem has no file locks.
  final Set<int> unsupported;

  /// `O_CLOEXEC`: the descriptor is closed in a process this one starts, so a
  /// child can never keep a lock alive.
  final int closeOnExec;
}

/// Thrown by [tryFlock] when the filesystem of the file has no file locks.
final class LockUnsupported implements Exception {
  /// The filesystem has no file locks.
  const LockUnsupported();
}

/// Thrown by [tryFlock] when the file could not be opened, whatever the
/// reason: the caller creates the file and tries once more.
final class LockOpenFailed implements Exception {
  /// The open of the file failed with [error].
  const LockOpenFailed(this.error);

  /// What the failed open reported.
  final FileSystemException error;
}

/// `O_RDWR` is 2 in `fcntl.h` on Linux, Android and Apple platforms.
const int _openReadWrite = 2;

/// `LOCK_SH`, `LOCK_EX`, `LOCK_NB` and `LOCK_UN` in `sys/file.h`, the same on
/// Linux, Android and Apple platforms.
const int _lockShared = 1;
const int _lockExclusive = 2;
const int _lockNonBlocking = 4;
const int _lockUnlock = 8;

/// `EINTR`, the same on every platform here.
const int _interrupted = 4;

/// The most times a call interrupted by a signal is made again.
const int _interruptedTries = 16;

/// Takes a lock on the file at [path] without waiting: shared when [shared],
/// else exclusive. Answers null when another holds it in the way. Throws
/// [LockOpenFailed] when the file cannot be opened, [LockUnsupported] when the
/// filesystem has no file locks, and a [FileSystemException] for any other
/// failure.
StoreLock? tryFlock(
  String path,
  PosixLockNumbers numbers, {
  bool shared = false,
}) {
  final native = path.toNativeUtf8();
  try {
    // `open` is called with two arguments, since a variadic C function called
    // through a fixed signature passes its third one wrongly on Apple arm64;
    // the file exists already, so no mode is needed.
    final fd = _open(native.cast<Char>(), _openReadWrite | numbers.closeOnExec);
    if (fd < 0) {
      throw LockOpenFailed(posixFailure('open failed', path, posixErrno()));
    }
    var code = 0;
    for (var attempt = 0; attempt < _interruptedTries; attempt++) {
      final mode = shared ? _lockShared : _lockExclusive;
      if (_flock(fd, mode | _lockNonBlocking) == 0) {
        return _Flock(fd);
      }
      code = posixErrno();
      if (code != _interrupted) break;
    }
    _close(fd);
    if (code == numbers.wouldBlock) return null;
    if (numbers.unsupported.contains(code)) throw const LockUnsupported();
    throw posixFailure('flock failed', path, code);
  } finally {
    calloc.free(native);
  }
}

final class _Flock implements StoreLock {
  _Flock(this._fd);

  final int _fd;
  bool _released = false;

  @override
  Future<void> release() async {
    if (_released) return;
    _released = true;
    // Unlocked before it is closed: a child that inherited the descriptor
    // through a plain `fork` must not keep the lock alive.
    _flock(_fd, _lockUnlock);
    _close(_fd);
  }
}

typedef _OpenC = Int Function(Pointer<Char> path, Int flags, VarArgs<()> rest);
typedef _OpenDart = int Function(Pointer<Char> path, int flags);

/// Lookups run once per isolate, on first use, so importing this file on a
/// system without a symbol never fails.
final DynamicLibrary _process = DynamicLibrary.process();

final _OpenDart _open = _process
    .lookup<NativeFunction<_OpenC>>('open')
    .asFunction();

final int Function(int fd, int operation) _flock = _process
    .lookupFunction<Int Function(Int, Int), int Function(int, int)>('flock');

final int Function(int fd) _close = _process
    .lookupFunction<Int Function(Int), int Function(int)>('close');
