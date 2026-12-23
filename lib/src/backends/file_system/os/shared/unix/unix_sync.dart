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

import 'package:cellar/src/backends/file_system/os/helper_isolate.dart' as io;
import 'package:ffi/ffi.dart';

/// Which call makes a descriptor's data and entries reach the disk.
enum PosixSync {
  /// `fsync(fd)`.
  fsync,

  /// `fcntl(fd, F_BARRIERFSYNC)`: Apple's "fsync + issue barrier to drive",
  /// then `fsync(fd)` when that call fails (see [syncDescriptor]).
  barrierFsync,

  /// `fcntl(fd, F_FULLFSYNC)`: Apple's "fsync + ask the drive to flush to
  /// the media". No fallback.
  fullFsync,
}

/// Make the data of [files], then the entries of [folders], reach the disk
/// with [how], in one isolate.
///
/// Throws [FileSystemException] naming the path and the call at the first
/// failure and flushes nothing after it. A failed flush is never retried:
/// after one, the kernel may have dropped the data it could not write. The
/// error number in the exception is read after the call returns and is best
/// effort.
Future<void> flushPosix({
  required List<String> files,
  required List<String> folders,
  required PosixSync how,
  io.NativeIo? nativeIo,
}) {
  if (files.isEmpty && folders.isEmpty) return Future<void>.value();
  return (nativeIo ?? io.nativeIo).run(() => _flushNow(files, folders, how));
}

void _flushNow(List<String> files, List<String> folders, PosixSync how) {
  final paths = [...files, ...folders];
  // Linux and Android flush every path with fsync, so no device is asked for.
  final calls = how == PosixSync.fsync
      ? [for (final _ in paths) PosixSync.fsync]
      : planFlushes(how, [for (final path in paths) posixDeviceOf(path)]);
  for (var i = 0; i < paths.length; i++) {
    _sync(paths[i], calls[i]);
  }
}

/// Flushes one descriptor with [how], calling [barrier], [full] or [plain]
/// (each returns 0 on success); true when the flush succeeded.
///
/// A level is never weakened silently, with one exception that does not
/// depend on `errno`: when the barrier call fails for any reason (a filesystem
/// without the command, such as FAT or a network share), `relaxed` falls
/// back to [plain] on the same descriptor, and fails only if that fails
/// too. [PosixSync.fullFsync] has no fallback.
bool syncDescriptor(
  PosixSync how, {
  required int Function() barrier,
  required int Function() full,
  required int Function() plain,
}) => switch (how) {
  PosixSync.fsync => plain() == 0,
  PosixSync.barrierFsync => barrier() == 0 || plain() == 0,
  PosixSync.fullFsync => full() == 0,
};

/// The message of a flush that [syncDescriptor] reported as failed.
String flushFailureMessage(PosixSync how) => switch (how) {
  PosixSync.fsync => 'fsync failed',
  PosixSync.barrierFsync =>
    'fcntl(F_BARRIERFSYNC) and the fsync after it failed',
  PosixSync.fullFsync =>
    'fcntl(F_FULLFSYNC) failed: the disk could not make the write '
        'durable to the strict level',
};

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
    if (fd < 0) throw _failure('open failed', path);
    try {
      final flushed = syncDescriptor(
        how,
        barrier: () => _fcntl(fd, _fcntlBarrierFsync, 0),
        full: () => _fcntl(fd, _fcntlFullFsync, 0),
        plain: () => _fsync(fd),
      );
      if (!flushed) throw _failure(flushFailureMessage(how), path);
    } finally {
      // A close error on a read-only descriptor says nothing about the data.
      _close(fd);
    }
  } finally {
    calloc.free(native);
  }
}

/// The failure [message] on [path], built at once, since `errno` is only
/// meaningful until the next call. Even so, the number is read after the
/// call has returned to Dart, so it may belong to a later call.
FileSystemException _failure(String message, String path) =>
    posixFailure(message, path, _errno());

/// The error number the last call of this thread left, read right after the
/// call; zero when the C library has no accessor for it.
int posixErrno() => _errno();

/// The failure [message] on [path] with the error number [code].
FileSystemException posixFailure(String message, String path, int code) =>
    FileSystemException(
      message,
      path,
      OSError(_strerror(code).toDartString(), code),
    );

// `open` and `fcntl` are variadic in C. Apple's arm64 convention passes a
// variadic argument differently from a fixed one, so each is declared with
// [VarArgs]. `open` is declared with no variadic argument: the mode it
// reads is only for O_CREAT. `fcntl` is declared with one pointer-sized
// variadic argument, the 0 that the C library's `fcntl` reads for a command
// it does not know.
typedef _OpenC = Int Function(Pointer<Char> path, Int flags, VarArgs<()> rest);
typedef _OpenDart = int Function(Pointer<Char> path, int flags);

typedef _FcntlC = Int Function(
  Int fd,
  Int command,
  VarArgs<(IntPtr,)> argument,
);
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

/// The `fstat` with the 64-bit inode layout. On x86_64 Darwin the plain name is
/// the 32-bit one, so the 64-bit symbol is looked up first.
final int Function(int fd, Pointer<Uint8> stat) _fstat = _fstatReader();

int Function(int fd, Pointer<Uint8> stat) _fstatReader() {
  // Each name is a literal at its own lookup, as in [_errnoReader].
  if (_process.providesSymbol(r'fstat$INODE64')) {
    return _process.lookupFunction<
      Int Function(Int, Pointer<Uint8>),
      int Function(int, Pointer<Uint8>)
    >(r'fstat$INODE64');
  }
  return _process.lookupFunction<
    Int Function(Int, Pointer<Uint8>),
    int Function(int, Pointer<Uint8>)
  >('fstat');
}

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
  // Each name is a literal at its own lookup, never a variable in a loop: the
  // scan of this folder's system calls reads a symbol only where it is one.
  final Pointer<Int> Function()? location = _process.providesSymbol('__error')
      ? _process
            .lookupFunction<Pointer<Int> Function(), Pointer<Int> Function()>(
              '__error',
            )
      : _process.providesSymbol('__errno_location')
      ? _process
            .lookupFunction<Pointer<Int> Function(), Pointer<Int> Function()>(
              '__errno_location',
            )
      : _process.providesSymbol('__errno')
      ? _process
            .lookupFunction<Pointer<Int> Function(), Pointer<Int> Function()>(
              '__errno',
            )
      : null;
  return location == null ? () => 0 : () => location().value;
}

/// The call each path gets, in order, given the device each path is on. The
/// last path of each device gets [how] and the others `fsync`: a level call
/// also persists what the same device's descriptors fsynced before it, so one
/// level call per device is enough.
List<PosixSync> planFlushes(PosixSync how, List<int> devices) => [
  for (var i = 0; i < devices.length; i++)
    devices.skip(i + 1).contains(devices[i]) ? PosixSync.fsync : how,
];

/// Bytes a Darwin `struct stat` needs; its `st_dev` is the first field.
const int _statBytes = 256;

/// The device [path] is on: the `st_dev` of `fstat`, read as the first four
/// bytes of the struct. Darwin only.
int posixDeviceOf(String path) {
  final native = path.toNativeUtf8();
  try {
    final fd = _open(native.cast<Char>(), _openReadOnly);
    if (fd < 0) throw _failure('open failed', path);
    try {
      final stat = calloc<Uint8>(_statBytes);
      try {
        if (_fstat(fd, stat) != 0) throw _failure('fstat failed', path);
        return stat.cast<Int32>().value;
      } finally {
        calloc.free(stat);
      }
    } finally {
      _close(fd);
    }
  } finally {
    calloc.free(native);
  }
}
