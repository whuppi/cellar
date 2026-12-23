/// The POSIX descriptor calls through `dart:ffi`: `open`, `close` and `fsync`.
/// Every descriptor call a platform makes goes through here, so the symbols
/// have one home.
library;

import 'dart:ffi';

// `open` is variadic in C. Apple's arm64 convention passes a variadic argument
// differently from a fixed one, so it is declared with no variadic argument:
// the mode it reads is only for O_CREAT, and every caller passes an existing
// file.
typedef _OpenC = Int Function(Pointer<Char> path, Int flags, VarArgs<()> rest);
typedef _OpenDart = int Function(Pointer<Char> path, int flags);

/// Lookups run once, on first use, so importing this file on a system without
/// a symbol never fails.
final DynamicLibrary _process = DynamicLibrary.process();

final _OpenDart _open = _process
    .lookup<NativeFunction<_OpenC>>('open')
    .asFunction();

final int Function(int fd) _close = _process
    .lookupFunction<Int Function(Int), int Function(int)>('close');

final int Function(int fd) _fsync = _process
    .lookupFunction<Int Function(Int), int Function(int)>('fsync');

/// The descriptor of [path] opened with [flags], or a negative number when the
/// open failed.
int openFd(Pointer<Char> path, int flags) => _open(path, flags);

/// Closes [fd].
int closeFd(int fd) => _close(fd);

/// Flushes the data and metadata of [fd] with `fsync`.
int fsyncFd(int fd) => _fsync(fd);
