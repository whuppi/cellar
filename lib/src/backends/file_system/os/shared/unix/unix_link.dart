/// The POSIX `link` call, through `dart:ffi`: a second name for a file.
///
/// The call is quick, but it still goes to the disk, so [linkPosix] runs it in
/// one short-lived isolate and the caller's isolate never waits on it.
library;

import 'dart:ffi';
import 'dart:io' show FileSystemException, OSError, PathNotFoundException;

import 'package:cellar/src/backends/file_system/os/helper_isolate.dart' as io;
import 'package:cellar/src/backends/file_system/os/shared/unix/unix_sync.dart';
import 'package:ffi/ffi.dart';

/// `ENOENT`, "No such file or directory", on Linux, Android and Apple
/// platforms (`#define ENOENT 2`).
const int _noSuchFile = 2;

/// Makes [linkPath] a second name of the file at [existingPath].
///
/// Throws [PathNotFoundException] when the call fails with `ENOENT`, and a
/// [FileSystemException] carrying the error number for every other failure.
/// The error number is read right after the call returns, on the thread that
/// made it.
Future<void> linkPosix(
  String existingPath,
  String linkPath, {
  io.NativeIo? nativeIo,
}) async {
  final failure = await (nativeIo ?? io.nativeIo).run(
    () => _linkNow(existingPath, linkPath),
  );
  if (failure == null) return;
  final (message, code) = failure;
  if (code == _noSuchFile) {
    throw PathNotFoundException(
      existingPath,
      OSError(message, code),
      'link failed',
    );
  }
  throw FileSystemException('link failed', linkPath, OSError(message, code));
}

/// The message and error number of a failed call; null when it succeeded.
(String, int)? _linkNow(String existingPath, String linkPath) {
  final existing = existingPath.toNativeUtf8();
  final link = linkPath.toNativeUtf8();
  try {
    if (_link(existing.cast<Char>(), link.cast<Char>()) == 0) return null;
    final code = posixErrno();
    return (_strerror(code).toDartString(), code);
  } finally {
    calloc
      ..free(existing)
      ..free(link);
  }
}

final DynamicLibrary _process = DynamicLibrary.process();

final int Function(Pointer<Char> existing, Pointer<Char> link) _link = _process
    .lookupFunction<
      Int Function(Pointer<Char>, Pointer<Char>),
      int Function(Pointer<Char>, Pointer<Char>)
    >('link');

final Pointer<Utf8> Function(int code) _strerror = _process
    .lookupFunction<Pointer<Utf8> Function(Int), Pointer<Utf8> Function(int)>(
      'strerror',
    );
