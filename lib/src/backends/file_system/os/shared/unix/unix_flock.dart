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

/// The most times a call interrupted by a signal is made again.
const int _interruptedTries = 16;

/// Takes a lock on the file at [path] without waiting: shared when [shared],
/// else exclusive. Answers null when another holds it in the way. Throws
/// [LockOpenFailed] when the file cannot be opened, [LockUnsupported] when the
/// filesystem has no file locks, [NoLockRecord] when the system had no record
/// for the lock, and a [FileSystemException] for any other failure.
StoreLock? tryFlock(String path, UnixNumbers numbers, {bool shared = false}) {
  final (fd, stream) = _openStream(path, numbers);
  // The finalizer has the stream before the lock is asked for: an isolate can be
  // killed between any two calls, and none of them may leave a lock that
  // nothing closes.
  final lock = _Flock(fd, stream);
  _streams.attach(lock, stream, detach: lock);
  var granted = false;
  try {
    granted = _askFlock(fd, path, numbers, shared: shared);
  } finally {
    if (!granted) lock._close();
  }
  if (!granted) return null;
  return lock;
}

/// Opens the file at [path] and gives its descriptor to a stream. Throws
/// [LockOpenFailed] when it cannot be opened.
(int, Pointer<Void>) _openStream(String path, UnixNumbers numbers) {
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
    return (fd, stream);
  } finally {
    calloc.free(native);
  }
}

/// Asks for the lock of the file open as [fd] without waiting, and answers
/// whether it was granted: false when another open of the file holds it. Throws
/// as [tryFlock] does.
bool _askFlock(
  int fd,
  String path,
  UnixNumbers numbers, {
  required bool shared,
}) {
  var code = 0;
  for (var attempt = 0; attempt < _interruptedTries; attempt++) {
    final mode = shared ? lockShared : lockExclusive;
    if (_flock(fd, mode | lockNonBlocking) == 0) return true;
    code = numbers.errno();
    if (code != interrupted) break;
  }
  if (code == numbers.wouldBlock) return false;
  final failure = posixFailure('flock failed', path, code);
  if (numbers.unsupported.contains(code)) throw LockUnsupported(failure);
  if (code == numbers.noLockRecord) throw NoLockRecord(failure);
  throw failure;
}

/// A file that stays open to be locked many times. Its descriptor is closed as
/// that of a [tryFlock] is: by [close], by the collection that finds this object
/// and its lock unreachable, or by the end of the isolate, and a lock on it ends
/// with it.
final class FlockFile implements Finalizable {
  FlockFile._(this._path, this._numbers, this.descriptor, this._stream);

  /// Opens the file at [path]. Throws [LockOpenFailed] when it cannot.
  static FlockFile open(String path, UnixNumbers numbers) {
    final (fd, stream) = _openStream(path, numbers);
    final file = FlockFile._(path, numbers, fd, stream);
    _streams.attach(file, stream, detach: file);
    return file;
  }

  final String _path;
  final UnixNumbers _numbers;

  /// The number of the open file.
  final int descriptor;
  final Pointer<Void> _stream;
  bool _closed = false;

  /// Asks for the lock without waiting; null when another open of the file
  /// holds it. This open is granted it again, so the caller asks for one at a
  /// time. Throws as [tryFlock] does.
  StoreLock? ask({required bool shared}) =>
      _askFlock(descriptor, _path, _numbers, shared: shared)
      ? _FileLock(this)
      : null;

  /// Closes the file. Calling it again does nothing.
  void close() {
    if (_closed) return;
    _closed = true;
    _streams.detach(this);
    _fclose(_stream);
  }
}

/// The lock of an open [FlockFile], which it leaves open.
final class _FileLock implements StoreLock {
  _FileLock(this._file);

  final FlockFile _file;
  bool _released = false;

  @override
  Future<void> release() async {
    if (_released) return;
    _released = true;
    // A closed file has no lock, and its number may be another file's by now.
    if (!_file._closed) _flock(_file.descriptor, lockUnlock);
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

/// Closes the stream of each [_Flock] and [FlockFile] that nobody can reach any
/// more. A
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
