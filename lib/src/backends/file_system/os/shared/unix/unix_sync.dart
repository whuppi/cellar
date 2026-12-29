/// The POSIX flush of a path list: the data of files, then the entries of
/// folders, made durable one path at a time.
///
/// Dart has no call that flushes a folder, and its own `File.flush` is plain
/// `fsync` on Apple platforms, which is neither of the two Apple levels, so the
/// calls go through `dart:ffi` directly. The Apple calls are in
/// `shared/darwin/xnu_fcntl_sync.dart`; the calls block, so [flushPosix] runs
/// the whole list on the helper isolate and the caller's isolate never waits on
/// the disk.
library;

import 'dart:ffi';
import 'dart:io' show FileSystemException;

import 'package:cellar/src/backends/file_system/os/helper_isolate.dart' as io;
import 'package:cellar/src/backends/file_system/os/shared/unix/unix_errno.dart';
import 'package:cellar/src/backends/file_system/os/shared/unix/unix_fd.dart';
import 'package:cellar/src/backends/file_system/os/shared/unix/unix_numbers.dart';
import 'package:ffi/ffi.dart';

/// Which call makes a descriptor's data and entries reach the disk.
enum UnixSync {
  /// `fsync(fd)`.
  fsync,

  /// `fcntl(fd, F_BARRIERFSYNC)`: Apple's "fsync + issue barrier to drive",
  /// then `fsync(fd)` when that call says it is not supported (see
  /// [syncDescriptor]).
  barrierFsync,

  /// `fcntl(fd, F_FULLFSYNC)`: Apple's "fsync + ask the drive to flush to
  /// the media". No fallback.
  fullFsync,
}

/// Make the data of [files], then the entries of [folders], reach the disk
/// with [how], on the helper isolate. [syncPath] makes the call for one path;
/// [errno] is read on the isolate that made the call.
///
/// Throws [FileSystemException] naming the path and the call at the first
/// failure and flushes nothing after it. A failed flush is never retried:
/// after one, the kernel may have dropped the data it could not write. The
/// error number in the exception is read after the call returns and is best
/// effort.
Future<void> flushPosix({
  required List<String> files,
  required List<String> folders,
  required UnixSync how,
  required int Function() errno,
  required void Function(String path, UnixSync how) syncPath,
  io.HelperIsolate? helperIsolate,
}) {
  if (files.isEmpty && folders.isEmpty) return Future<void>.value();
  return (helperIsolate ?? io.helperIsolate).run(
    () => _flushNow(files, folders, how, errno, syncPath),
  );
}

void _flushNow(
  List<String> files,
  List<String> folders,
  UnixSync how,
  int Function() errno,
  void Function(String path, UnixSync how) syncPath,
) {
  final paths = [...files, ...folders];
  // Linux and Android flush every path with fsync, so no device is asked for.
  final calls = how == UnixSync.fsync
      ? [for (final _ in paths) UnixSync.fsync]
      : planFlushes(how, [
          for (final path in paths) posixDeviceOf(path, errno),
        ]);
  for (var i = 0; i < paths.length; i++) {
    syncPath(paths[i], calls[i]);
  }
}

/// Flushes the file or folder at [path] with `fsync`, on a descriptor opened
/// read-only: the call of every system that has no stronger one.
void fsyncPath(String path, int Function() errno) {
  final native = path.toNativeUtf8();
  try {
    final fd = openFd(native.cast<Char>(), openReadOnly);
    if (fd < 0) throw posixFailure('open failed', path, errno());
    try {
      if (fsyncFd(fd) != 0) throw posixFailure('fsync failed', path, errno());
    } finally {
      // A close error on a read-only descriptor says nothing about the data.
      closeFd(fd);
    }
  } finally {
    calloc.free(native);
  }
}

/// The errno values with which the barrier call says that the filesystem does
/// not support it: `ENOTSUP` 45, `EINVAL` 22 and `ENOTTY` 25 on Apple
/// platforms, the only ones that have the call.
const List<int> barrierUnsupportedErrnos = [45, 22, 25];

/// Flushes one descriptor with [how], calling [barrier], [full] or [plain]
/// (each returns 0 on success). Returns null when the flush succeeded, else the
/// message of the failure. [errno] is read right after a failed barrier call.
///
/// A level is never weakened silently, with one exception: when the barrier
/// call says the filesystem does not support it (a filesystem without the
/// command, such as FAT or a network share; see [barrierUnsupportedErrnos]),
/// `relaxed` falls back to [plain] on the same descriptor, and fails only if
/// that fails too. Any other barrier error is a failed flush, with no second
/// call, since the kernel may have dropped the data. [UnixSync.fullFsync] has
/// no fallback.
String? syncDescriptor(
  UnixSync how, {
  required int Function() barrier,
  required int Function() full,
  required int Function() plain,
  required int Function() errno,
}) => switch (how) {
  UnixSync.fsync => plain() == 0 ? null : flushFailureMessage(how),
  UnixSync.barrierFsync =>
    barrier() == 0
        ? null
        : barrierUnsupportedErrnos.contains(errno())
        ? (plain() == 0 ? null : barrierUnsupportedFsyncFailedMessage)
        : flushFailureMessage(how),
  UnixSync.fullFsync => full() == 0 ? null : flushFailureMessage(how),
};

/// The message of the barrier call's own failure, when the filesystem does not
/// say it is unsupported: no fsync was made after it.
const String barrierFailedMessage =
    'fcntl(F_BARRIERFSYNC) failed; no fsync was tried after it';

/// The message of an unsupported barrier whose fallback fsync failed too.
const String barrierUnsupportedFsyncFailedMessage =
    'fcntl(F_BARRIERFSYNC) is not supported here, and the fsync after it failed';

/// The message of a flush that [syncDescriptor] reported as failed.
String flushFailureMessage(UnixSync how) => switch (how) {
  UnixSync.fsync => 'fsync failed',
  UnixSync.barrierFsync => barrierFailedMessage,
  UnixSync.fullFsync =>
    'fcntl(F_FULLFSYNC) failed: the disk could not make the write '
        'durable to the strict level',
};

/// The call each path gets, in order, given the device each path is on. The
/// last path of each device gets [how] and the others `fsync`: a level call
/// also persists what the same device's descriptors fsynced before it, so one
/// level call per device is enough.
List<UnixSync> planFlushes(UnixSync how, List<int> devices) => [
  for (var i = 0; i < devices.length; i++)
    devices.skip(i + 1).contains(devices[i]) ? UnixSync.fsync : how,
];

/// Whether the folders [pathA] and [pathB] are on one device, asked on the
/// helper isolate. A folder that cannot be asked is on no device known to be
/// the other's. Darwin only.
Future<bool> onOneDevicePosix(
  String pathA,
  String pathB,
  int Function() errno, {
  io.HelperIsolate? helperIsolate,
}) => (helperIsolate ?? io.helperIsolate).run(() {
  try {
    return posixDeviceOf(pathA, errno) == posixDeviceOf(pathB, errno);
  } on FileSystemException {
    return false;
  }
});

/// The device [path] is on: the `st_dev` of `fstat`, read as the first four
/// bytes of the struct. Darwin only.
int posixDeviceOf(String path, int Function() errno) {
  final native = path.toNativeUtf8();
  try {
    final fd = openFd(native.cast<Char>(), openReadOnly);
    if (fd < 0) throw posixFailure('open failed', path, errno());
    try {
      final stat = calloc<Uint8>(unixStatBytes);
      try {
        if (_fstat(fd, stat) != 0) {
          throw posixFailure('fstat failed', path, errno());
        }
        return stat.cast<Int32>().value;
      } finally {
        calloc.free(stat);
      }
    } finally {
      closeFd(fd);
    }
  } finally {
    calloc.free(native);
  }
}

/// How many names the file open as [descriptor] has: the `st_nlink` of `fstat`,
/// zero once it is deleted; null when the call fails. Darwin only.
int? posixLinksOf(int descriptor) {
  final stat = calloc<Uint8>(unixStatBytes);
  try {
    if (_fstat(descriptor, stat) != 0) return null;
    return stat.cast<Uint16>()[unixStatLinksAt];
  } finally {
    calloc.free(stat);
  }
}

/// The `fstat` with the 64-bit inode layout. On x86_64 Darwin the plain name is
/// the 32-bit one, so the 64-bit symbol is looked up first.
final DynamicLibrary _process = DynamicLibrary.process();

final int Function(int fd, Pointer<Uint8> stat) _fstat = _fstatReader();

int Function(int fd, Pointer<Uint8> stat) _fstatReader() {
  // Each name is a literal at its own lookup, as in the errno readers.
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
