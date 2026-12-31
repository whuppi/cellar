/// Android quirks.
///
/// The cache folder is the app's cache directory, which the system may clear
/// file by file when the device is short of space. The kernel is Linux's, the
/// C library is bionic, so `errno` is `__errno`.
library;

import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/platform/android/android_errno.dart';
import 'package:cellar/src/backends/file_system/os/shared/dart_io/no_backup_exclusion.dart';
import 'package:cellar/src/backends/file_system/os/shared/linux_kernel/linux_kernel_numbers.dart';
import 'package:cellar/src/backends/file_system/os/shared/linux_kernel/proc_fd_hold.dart';
import 'package:cellar/src/backends/file_system/os/shared/unix/unix_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/shared/unix/unix_numbers.dart';
import 'package:cellar/src/backends/file_system/os/shared/unix/unix_zlib.dart';
import 'package:cellar/src/foundation/crc32.dart';

/// Android: the system clears the app's cache folder file by file.
class AndroidFileSystemOs extends UnixFileSystemOs with NoBackupExclusion {
  /// Creates an Android port using [helperIsolate] for synchronous native
  /// calls.
  AndroidFileSystemOs({super.helperIsolate, super.longCalls});

  @override
  final UnixNumbers numbers = linuxKernelNumbersWith(androidErrno);

  @override
  Future<HeldFile?> holdOpen(String path) async =>
      holdOpenProcFd(path, numbers);

  @override
  Future<String?> pathOfDescriptor(int descriptor) =>
      procPathOfDescriptor(descriptor);

  /// `fsync` returns once the change is on the disk.
  @override
  Future<bool> keepsOrder(String first, {required String? then}) async => true;

  @override
  late final SystemCrc32? systemCrc32 = zlibCrc32('libz.so');

  /// The system clears the app's cache folder file by file when short of
  /// space.
  @override
  bool get cacheRootIsCleanedFileByFile => true;
}
