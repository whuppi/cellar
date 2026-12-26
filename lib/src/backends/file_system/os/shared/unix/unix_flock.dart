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

import 'package:cellar/src/backends/file_system/os/file_system_os.dart'
    show StoreLock;
import 'package:cellar/src/backends/file_system/os/shared/unix/unix_errno.dart';
import 'package:cellar/src/backends/file_system/os/shared/unix/unix_numbers.dart';
import 'package:cellar/src/backends/file_system/os/store_lock.dart';
import 'package:ffi/ffi.dart';

/// Thrown by [tryFlock] when the system answered that the filesystem of the
/// file has no file locks.
final class LockUnsupported implements Exception {
  /// The lock failed with [error].
  const LockUnsupported(this.error);

  /// What the failed lock reported.
  final FileSystemException error;
}

/// Thrown by [tryFlock] when the system had no lock record to give
/// ([UnixNumbers.noLockRecord]).
final class NoLockRecord implements Exception {
  /// The lock failed with [error].
  const NoLockRecord(this.error);

  /// What the failed lock reported.
  final FileSystemException error;
}

/// Thrown by [tryFlock] when the file could not be opened, whatever the
/// reason: the caller creates the file and tries once more.
final class LockOpenFailed implements Exception {
  /// The open of the file failed with [error].
  const LockOpenFailed(this.error);

  /// What the failed open reported.
  final FileSystemException error;
}

/// The most times a call interrupted by a signal is made again.
const int _interruptedTries = 16;

/// Takes a lock on the file at [path] without waiting: shared when [shared],
/// else exclusive. Answers null when another holds it in the way. Throws
/// [LockOpenFailed] when the file cannot be opened, [LockUnsupported] when the
/// filesystem has no file locks, [NoLockRecord] when the system had no record
/// for the lock, and a [FileSystemException] for any other failure.
StoreLock? tryFlock(String path, UnixNumbers numbers, {bool shared = false}) {
  final native = path.toNativeUtf8();
  try {
    // `open` is called with two arguments, since a variadic C function called
    // through a fixed signature passes its third one wrongly on Apple arm64;
    // the file exists already, so no mode is needed.
    final fd = _open(native.cast<Char>(), openReadWrite | numbers.closeOnExec);
    if (fd < 0) {
      throw LockOpenFailed(posixFailure('open failed', path, numbers.errno()));
    }
    var code = 0;
    for (var attempt = 0; attempt < _interruptedTries; attempt++) {
      final mode = shared ? lockShared : lockExclusive;
      if (_flock(fd, mode | lockNonBlocking) == 0) {
        return _Flock(fd);
      }
      code = numbers.errno();
      if (code != interrupted) break;
    }
    _close(fd);
    if (code == numbers.wouldBlock) return null;
    final failure = posixFailure('flock failed', path, code);
    if (numbers.unsupported.contains(code)) throw LockUnsupported(failure);
    if (code == numbers.noLockRecord) throw NoLockRecord(failure);
    throw failure;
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
    _flock(_fd, lockUnlock);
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
