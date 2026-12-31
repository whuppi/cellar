/// The two Apple flush calls through `dart:ffi`: `fcntl` with `F_BARRIERFSYNC`
/// and `F_FULLFSYNC`, each on a descriptor opened read-only, then `close`.
///
/// Neither call exists on Linux or Android, which flush with `fsync` alone
/// (`shared/unix/unix_sync.dart`). `fcntl` is variadic in C, so it is declared
/// with one pointer-sized variadic argument, the 0 that the C library's `fcntl`
/// reads for a command it does not know.
library;

import 'dart:ffi';

import 'package:cellar/src/backends/file_system/os/shared/darwin/apple_flush.dart';
import 'package:cellar/src/backends/file_system/os/shared/darwin/darwin_errno.dart';
import 'package:cellar/src/backends/file_system/os/shared/darwin/xnu_numbers.dart';
import 'package:cellar/src/backends/file_system/os/shared/unix/unix_errno.dart';
import 'package:cellar/src/backends/file_system/os/shared/unix/unix_fd.dart';
import 'package:cellar/src/backends/file_system/os/shared/unix/unix_numbers.dart';
import 'package:cellar/src/backends/file_system/os/shared/unix/unix_sync.dart';
import 'package:ffi/ffi.dart';

/// The calls of XNU, the kernel of macOS and iOS. Each error number is read
/// right after its failed call.
final class XnuFlushCalls implements AppleFlushCalls {
  /// The real calls.
  const XnuFlushCalls();

  @override
  int open(String path) {
    final native = path.toNativeUtf8();
    try {
      final fd = openFd(native.cast<Char>(), openReadOnly);
      if (fd < 0) throw posixFailure('open failed', path, darwinErrno());
      return fd;
    } finally {
      calloc.free(native);
    }
  }

  @override
  void fsync(int descriptor, String path) {
    if (fsyncFd(descriptor) != 0) {
      throw posixFailure('fsync failed', path, darwinErrno());
    }
  }

  @override
  int deviceOf(int descriptor, String path) =>
      posixDeviceOfDescriptor(descriptor, path, darwinErrno);

  @override
  LevelFailure? sync(int descriptor, UnixSync level) {
    final message = syncDescriptor(
      level,
      barrier: () => _fcntl(descriptor, xnuFcntlBarrierFsync, 0),
      full: () => _fcntl(descriptor, xnuFcntlFullFsync, 0),
      plain: () => fsyncFd(descriptor),
      errno: darwinErrno,
    );
    return message == null ? null : (message: message, code: darwinErrno());
  }

  /// A close error on a read-only descriptor says nothing about the data.
  @override
  void close(int descriptor) => closeFd(descriptor);
}

typedef _FcntlC = Int Function(
  Int fd,
  Int command,
  VarArgs<(IntPtr,)> argument,
);
typedef _FcntlDart = int Function(int fd, int command, int argument);

/// Lookups run once, on first use, so importing this file on a system without
/// a symbol never fails.
final DynamicLibrary _process = DynamicLibrary.process();

final _FcntlDart _fcntl = _process
    .lookup<NativeFunction<_FcntlC>>('fcntl')
    .asFunction();
