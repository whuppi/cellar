/// The POSIX flush calls, through `dart:ffi`: `open`, then `fsync` or
/// `fcntl`, then `close`, on each path.
///
/// Dart has no call that flushes a folder, and its own `File.flush` is plain
/// `fsync` on Apple platforms, which is neither of the two Apple levels, so
/// these go through the C library directly. `fsync` works on a descriptor
/// opened read-only on Linux, Android and Apple platforms, which is how a
/// folder is flushed at all.
///
/// The calls block, so [flushPosix] runs the whole list in one short-lived
/// isolate and the caller's isolate never waits on the disk.
library;

import 'dart:ffi';
import 'dart:io' show FileSystemException, OSError;
import 'dart:isolate';

import 'package:ffi/ffi.dart';

/// Which call makes a descriptor's data and entries reach the disk.
enum PosixSync {
  /// `fsync(fd)`.
  fsync('fsync'),

  /// `fcntl(fd, F_BARRIERFSYNC)`: Apple's "fsync + issue barrier to drive".
  barrierFsync('fcntl(F_BARRIERFSYNC)'),

  /// `fcntl(fd, F_FULLFSYNC)`: Apple's "fsync + ask the drive to flush to
  /// the media".
  fullFsync('fcntl(F_FULLFSYNC)');

  const PosixSync(this.callName);

  /// The call as the error message names it.
  final String callName;
}

/// Make the data of [files], then the entries of [folders], reach the disk
/// with [how], in one isolate.
///
/// Throws [FileSystemException] naming the path and the call at the first
/// failure and flushes nothing after it. A failed flush is never retried:
/// after one, the kernel may have dropped the data it could not write.
Future<void> flushPosix({
  required List<String> files,
  required List<String> folders,
  required PosixSync how,
}) {
  if (files.isEmpty && folders.isEmpty) return Future<void>.value();
  return Isolate.run(() => _flushNow(files, folders, how));
}

void _flushNow(List<String> files, List<String> folders, PosixSync how) {
  for (final path in files) {
    _sync(path, how);
  }
  for (final path in folders) {
    _sync(path, how);
  }
}

/// O_RDONLY is 0 in `fcntl.h` on Linux, Android and Apple platforms.
const int _openReadOnly = 0;

/// `#define F_FULLFSYNC 51` and `#define F_BARRIERFSYNC 85` in XNU's
/// `bsd/sys/fcntl.h`.
const int _fcntlFullFsync = 51;
const int _fcntlBarrierFsync = 85;

void _sync(String path, PosixSync how) {
  final native = path.toNativeUtf8();
  try {
    final fd = _open(native.cast<Char>(), _openReadOnly);
    if (fd < 0) throw _failure('open', path);
    try {
      final result = switch (how) {
        PosixSync.fsync => _fsync(fd),
        PosixSync.barrierFsync => _fcntl(fd, _fcntlBarrierFsync, 0),
        PosixSync.fullFsync => _fcntl(fd, _fcntlFullFsync, 0),
      };
      if (result != 0) throw _failure(how.callName, path);
    } finally {
      // A close error on a read-only descriptor says nothing about the data.
      _close(fd);
    }
  } finally {
    calloc.free(native);
  }
}

/// The failure of [call] on [path], built at once: `errno` holds the code
/// of the call that just failed only until the next call.
FileSystemException _failure(String call, String path) {
  final code = _errno();
  return FileSystemException(
    '$call failed',
    path,
    OSError(_strerror(code).toDartString(), code),
  );
}

// `open` and `fcntl` are variadic in C. Apple's arm64 convention passes a
// variadic argument differently from a fixed one, so each is declared with
// [VarArgs]. `open` is declared with no variadic argument: the mode it
// reads is only for O_CREAT. `fcntl` is declared with one pointer-sized
// variadic argument, the 0 that the C library's `fcntl` reads for a command
// it does not know.
typedef _OpenC = Int Function(Pointer<Char> path, Int flags, VarArgs<()> rest);
typedef _OpenDart = int Function(Pointer<Char> path, int flags);

typedef _FcntlC =
    Int Function(Int fd, Int command, VarArgs<(IntPtr,)> argument);
typedef _FcntlDart = int Function(int fd, int command, int argument);

/// Lookups run once per isolate, on first use, so importing this file on a
/// system without a symbol never fails.
final DynamicLibrary _process = DynamicLibrary.process();

final _OpenDart _open = _process
    .lookup<NativeFunction<_OpenC>>('open')
    .asFunction();

final _FcntlDart _fcntl = _process
    .lookup<NativeFunction<_FcntlC>>('fcntl')
    .asFunction();

final int Function(int fd) _fsync = _process
    .lookupFunction<Int Function(Int), int Function(int)>('fsync');

final int Function(int fd) _close = _process
    .lookupFunction<Int Function(Int), int Function(int)>('close');

final Pointer<Utf8> Function(int code) _strerror = _process
    .lookupFunction<Pointer<Utf8> Function(Int), Pointer<Utf8> Function(int)>(
      'strerror',
    );

/// The C library's accessor for the calling thread's `errno`: `__error` on
/// Apple platforms, `__errno_location` on glibc and musl, `__errno` on
/// Android. Zero when none is found; the error then still names the call
/// and the path.
final int Function() _errno = _errnoReader();

int Function() _errnoReader() {
  for (final name in const ['__error', '__errno_location', '__errno']) {
    if (_process.providesSymbol(name)) {
      final location = _process
          .lookupFunction<Pointer<Int> Function(), Pointer<Int> Function()>(
            name,
          );
      return () => location().value;
    }
  }
  return () => 0;
}
