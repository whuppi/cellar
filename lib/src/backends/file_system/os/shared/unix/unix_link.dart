/// The POSIX `link` call, through `dart:ffi`: a second name for a file.
///
/// The call is quick, but it still goes to the disk, so [linkPosix] runs it in
/// one short-lived isolate and the caller's isolate never waits on it.
library;

import 'dart:ffi';
import 'dart:io' show FileSystemException, OSError, PathNotFoundException;

import 'package:cellar/src/backends/file_system/os/helper_isolate.dart' as io;
import 'package:cellar/src/backends/file_system/os/shared/unix/unix_errno.dart';
import 'package:cellar/src/backends/file_system/os/shared/unix/unix_numbers.dart';
import 'package:ffi/ffi.dart';

/// Makes [linkPath] a second name of the file at [existingPath]. [errno] is
/// read right after the call returns, on the isolate that made it.
///
/// Throws [PathNotFoundException] when the call fails with `ENOENT`, and a
/// [FileSystemException] carrying the error number for every other failure.
Future<void> linkPosix(
  String existingPath,
  String linkPath, {
  required int Function() errno,
  io.HelperIsolate? helperIsolate,
}) async {
  final failure = await (helperIsolate ?? io.helperIsolate).run(
    () => _linkNow(existingPath, linkPath, errno),
  );
  if (failure == null) return;
  final (message, code) = failure;
  if (code == noSuchFile) {
    throw PathNotFoundException(
      existingPath,
      OSError(message, code),
      'link failed',
    );
  }
  throw FileSystemException('link failed', linkPath, OSError(message, code));
}

/// The message and error number of a failed call; null when it succeeded.
(String, int)? _linkNow(
  String existingPath,
  String linkPath,
  int Function() errno,
) {
  final existing = existingPath.toNativeUtf8();
  final link = linkPath.toNativeUtf8();
  try {
    if (_link(existing.cast<Char>(), link.cast<Char>()) == 0) return null;
    final code = errno();
    return (unixStrerror(code), code);
  } finally {
    calloc
      ..free(existing)
      ..free(link);
  }
}

/// Lookups run once, on first use, so importing this file on a system without
/// a symbol never fails.
final DynamicLibrary _process = DynamicLibrary.process();

final int Function(Pointer<Char> existing, Pointer<Char> link) _link = _process
    .lookupFunction<
      Int Function(Pointer<Char>, Pointer<Char>),
      int Function(Pointer<Char>, Pointer<Char>)
    >('link');
