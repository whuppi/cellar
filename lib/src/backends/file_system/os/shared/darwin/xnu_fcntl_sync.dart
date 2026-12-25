/// The two Apple flush calls through `dart:ffi`: `fcntl` with `F_BARRIERFSYNC`
/// and `F_FULLFSYNC`, each on a descriptor opened read-only, then `close`.
///
/// Neither call exists on Linux or Android, which flush with `fsync` alone
/// (`shared/unix/unix_sync.dart`). `fcntl` is variadic in C, so it is declared
/// with one pointer-sized variadic argument, the 0 that the C library's `fcntl`
/// reads for a command it does not know.
library;

import 'dart:ffi';

import 'package:cellar/src/backends/file_system/os/shared/darwin/xnu_numbers.dart';
import 'package:cellar/src/backends/file_system/os/shared/unix/unix_errno.dart';
import 'package:cellar/src/backends/file_system/os/shared/unix/unix_fd.dart';
import 'package:cellar/src/backends/file_system/os/shared/unix/unix_numbers.dart';
import 'package:cellar/src/backends/file_system/os/shared/unix/unix_sync.dart';
import 'package:ffi/ffi.dart';

/// Flushes the file or folder at [path] with [how], on a descriptor opened
/// read-only. [errno] is read right after each failed call.
void xnuSyncPath(String path, UnixSync how, int Function() errno) {
  final native = path.toNativeUtf8();
  try {
    final fd = openFd(native.cast<Char>(), openReadOnly);
    if (fd < 0) throw posixFailure('open failed', path, errno());
    try {
      final flushed = syncDescriptor(
        how,
        barrier: () => _fcntl(fd, xnuFcntlBarrierFsync, 0),
        full: () => _fcntl(fd, xnuFcntlFullFsync, 0),
        plain: () => fsyncFd(fd),
        errno: errno,
      );
      if (!flushed) throw posixFailure(flushFailureMessage(how), path, errno());
    } finally {
      // A close error on a read-only descriptor says nothing about the data.
      closeFd(fd);
    }
  } finally {
    calloc.free(native);
  }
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
