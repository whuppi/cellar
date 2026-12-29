/// The path XNU gives an open file, through `fcntl(F_GETPATH)`.
library;

import 'dart:ffi';

import 'package:cellar/src/backends/file_system/os/shared/darwin/xnu_numbers.dart';
import 'package:cellar/src/backends/file_system/os/shared/unix/unix_sync.dart';
import 'package:ffi/ffi.dart';

/// The path the file open as [descriptor] has now, after a rename of the file
/// or of a folder above it too; empty when the file has no name any more, and
/// null when the system does not say.
///
/// `F_GETPATH` alone is not enough: for a deleted file it still answers the
/// name the file had, so the file made there next would pass for the old one.
/// The link count is what tells.
String? xnuPathOfDescriptor(int descriptor) {
  final links = posixLinksOf(descriptor);
  if (links == null) return null;
  if (links == 0) return '';
  final path = calloc<Char>(xnuMaxPathBytes);
  try {
    if (_fcntl(descriptor, xnuFcntlGetPath, path) != 0) return null;
    return path.cast<Utf8>().toDartString();
  } on FormatException {
    // A name that is not UTF-8, which dart:io could not be asked about.
    return null;
  } finally {
    calloc.free(path);
  }
}

typedef _FcntlC = Int Function(
  Int fd,
  Int command,
  VarArgs<(Pointer<Char>,)> path,
);

final int Function(int fd, int command, Pointer<Char> path) _fcntl =
    DynamicLibrary.process()
        .lookup<NativeFunction<_FcntlC>>('fcntl')
        .asFunction();
