import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/platform/linux/linux_errno.dart';
import 'package:cellar/src/backends/file_system/os/shared/dart_io/no_backup_exclusion.dart';
import 'package:cellar/src/backends/file_system/os/shared/linux_kernel/linux_kernel_numbers.dart';
import 'package:cellar/src/backends/file_system/os/shared/linux_kernel/proc_fd_hold.dart';
import 'package:cellar/src/backends/file_system/os/shared/unix/unix_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/shared/unix/unix_numbers.dart';
import 'package:cellar/src/backends/file_system/os/shared/unix/unix_zlib.dart';
import 'package:cellar/src/foundation/crc32.dart';

/// Linux: the asm-generic numbers of the kernel, glibc or musl's `errno`, and a
/// held file named by `/proc/<pid>/fd`.
class LinuxFileSystemOs extends UnixFileSystemOs with NoBackupExclusion {
  /// Creates a Linux port using [helperIsolate] for synchronous native calls.
  LinuxFileSystemOs({super.helperIsolate, super.longCalls});

  @override
  final UnixNumbers numbers = linuxKernelNumbersWith(linuxErrno);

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
  late final SystemCrc32? systemCrc32 = zlibCrc32('libz.so.1');

  @override
  bool get cacheRootIsCleanedFileByFile => false;
}
