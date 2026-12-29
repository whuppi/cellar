/// The POSIX file lock, through `dart:ffi`: `open`, `fdopen`, `flock`,
/// `fclose`.
///
/// Dart's own `RandomAccessFile.lock` is an `fcntl` record lock on Linux,
/// Android, macOS and iOS. Such a lock belongs to the process, so a second
/// isolate of one process is granted a lock the first holds. `flock` belongs
/// to the open file description: every open of the file excludes every other,
/// in one process or in two, and the kernel drops the lock when its holder
/// dies.
///
/// A descriptor is a number, and nothing closes it when the isolate that holds
/// it is killed: a hot restart in the middle of a commit would leave the lock
/// held for as long as the process runs. So the descriptor is given to a
/// stream, whose address a [NativeFinalizer] can close with `fclose`: the lock
/// ends with its isolate, and the kernel ends it with the process.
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
    final stream = _fdopen(fd, _readWrite);
    if (stream == nullptr) {
      final failure = posixFailure('open failed', path, numbers.errno());
      _close(fd);
      throw LockOpenFailed(failure);
    }
    // The finalizer has the stream before the lock is asked for: an isolate
    // can be killed between any two calls, and none of them may leave a lock
    // that nothing closes.
    final lock = _Flock(fd, stream);
    _streams.attach(lock, stream, detach: lock);
    var code = 0;
    for (var attempt = 0; attempt < _interruptedTries; attempt++) {
      final mode = shared ? lockShared : lockExclusive;
      if (_flock(fd, mode | lockNonBlocking) == 0) {
        return lock;
      }
      code = numbers.errno();
      if (code != interrupted) break;
    }
    lock._close();
    if (code == numbers.wouldBlock) return null;
    final failure = posixFailure('flock failed', path, code);
    if (numbers.unsupported.contains(code)) throw LockUnsupported(failure);
    if (code == numbers.noLockRecord) throw NoLockRecord(failure);
    throw failure;
  } finally {
    calloc.free(native);
  }
}

final class _Flock implements StoreLock, Finalizable {
  _Flock(this._fd, this._stream);

  final int _fd;

  /// The stream that owns [_fd]: closing it closes the descriptor, so nothing
  /// else may.
  final Pointer<Void> _stream;
  bool _released = false;

  @override
  Future<void> release() async {
    if (_released) return;
    _released = true;
    // Unlocked before it is closed: a child that inherited the descriptor
    // through a plain `fork` must not keep the lock alive. And before it is
    // detached: an isolate killed in between leaves a descriptor, not a lock.
    _flock(_fd, lockUnlock);
    _close();
  }

  void _close() {
    _streams.detach(this);
    _fclose(_stream);
  }
}

/// Closes the stream of each [_Flock] that nobody can release any more. A
/// top-level variable, so it lives as long as its isolate.
final NativeFinalizer _streams = NativeFinalizer(
  _process.lookup<NativeFinalizerFunction>('fclose'),
);

/// The mode of the streams, as `fdopen` reads it: that of the descriptor's
/// [openReadWrite]. Made once per isolate and never freed.
final Pointer<Char> _readWrite = 'r+'.toNativeUtf8(allocator: malloc).cast();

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

final Pointer<Void> Function(int fd, Pointer<Char> mode) _fdopen = _process
    .lookupFunction<
      Pointer<Void> Function(Int, Pointer<Char>),
      Pointer<Void> Function(int, Pointer<Char>)
    >('fdopen');

final int Function(Pointer<Void> stream) _fclose = _process
    .lookupFunction<Int Function(Pointer<Void>), int Function(Pointer<Void>)>(
      'fclose',
    );
