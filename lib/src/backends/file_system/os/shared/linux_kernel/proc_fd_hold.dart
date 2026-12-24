/// A file kept open through `dart:ffi`, named by its descriptor's path.
///
/// On Linux and Android the kernel gives every open file the path
/// `/proc/<pid>/fd/<n>`. Opening that path opens the same file, with a
/// position of its own, also after the file's name was renamed over or
/// deleted.
library;

import 'dart:ffi';
import 'dart:io' show pid;

import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/shared/unix/unix_errno.dart';
import 'package:cellar/src/backends/file_system/os/shared/unix/unix_fd.dart';
import 'package:cellar/src/backends/file_system/os/shared/unix/unix_numbers.dart';
import 'package:ffi/ffi.dart';

/// Opens the file at [path] for reading and keeps it open: the answer's path
/// is `/proc/<pid>/fd/<n>` of the descriptor, and `close` closes it, once.
/// Throws a `FileSystemException` carrying the error number when the open
/// fails. The call is made on the calling isolate: an open is as quick as the
/// lock's own.
HeldFile holdOpenProcFd(String path, UnixNumbers numbers) {
  final native = path.toNativeUtf8();
  try {
    // `open` is called with two arguments, as in `tryFlock`: a variadic C
    // function called through a fixed signature passes its third one wrongly
    // on Apple arm64, and the file exists already.
    final fd = openFd(native.cast<Char>(), openReadOnly | numbers.closeOnExec);
    if (fd < 0) throw posixFailure('open failed', path, numbers.errno());
    var closed = false;
    return (
      path: '/proc/$pid/fd/$fd',
      close: () async {
        if (closed) return;
        closed = true;
        closeFd(fd);
      },
    );
  } finally {
    calloc.free(native);
  }
}
