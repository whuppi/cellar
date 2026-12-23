/// A file kept open through `dart:ffi`, named by its descriptor's path.
///
/// On Linux and Android the kernel gives every open file the path
/// `/proc/<pid>/fd/<n>`. Opening that path opens the same file, with a
/// position of its own, also after the file's name was renamed over or
/// deleted.
library;

import 'dart:ffi';
import 'dart:io' show FileSystemException, pid;

import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/shared/unix/unix_flock.dart';
import 'package:cellar/src/backends/file_system/os/shared/unix/unix_sync.dart';
import 'package:ffi/ffi.dart';

/// `O_RDONLY` is 0 in `fcntl.h` on Linux, Android and Apple platforms.
const int _openReadOnly = 0;

/// Opens the file at [path] for reading and keeps it open: the answer's path
/// is `/proc/<pid>/fd/<n>` of the descriptor, and `close` closes it, once.
/// Throws a [FileSystemException] carrying the error number when the open
/// fails. The call is made on the calling isolate: an open is as quick as the
/// lock's own.
HeldFile holdOpenPosix(String path, PosixLockNumbers numbers) {
  final native = path.toNativeUtf8();
  try {
    // `open` is called with two arguments, as in `tryFlock`: a variadic C
    // function called through a fixed signature passes its third one wrongly
    // on Apple arm64, and the file exists already.
    final fd = _open(native.cast<Char>(), _openReadOnly | numbers.closeOnExec);
    if (fd < 0) throw posixFailure('open failed', path, posixErrno());
    var closed = false;
    return (
      path: '/proc/$pid/fd/$fd',
      close: () async {
        if (closed) return;
        closed = true;
        _close(fd);
      },
    );
  } finally {
    calloc.free(native);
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

final int Function(int fd) _close = _process
    .lookupFunction<Int Function(Int), int Function(int)>('close');
