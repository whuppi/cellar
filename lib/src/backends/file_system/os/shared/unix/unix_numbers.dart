/// The numbers the POSIX calls use on every system cellar claims, and the shape
/// of one system's table ([UnixNumbers]). The instances are in the folder of
/// each family: `linux_kernel/`, `darwin/`.
library;

/// The numbers one family of operating systems needs, and the reader of its
/// error number.
final class UnixNumbers {
  /// The numbers of one family.
  const UnixNumbers({
    required this.wouldBlock,
    required this.unsupported,
    required this.noLockRecord,
    required this.closeOnExec,
    required this.pathTooLong,
    required this.noSpace,
    required this.overQuota,
    required this.flushRefusals,
    required this.folderGoing,
    required this.errno,
  });

  /// The error number of a lock that is held by another.
  final int wouldBlock;

  /// The error numbers that say the filesystem has no file locks.
  final Set<int> unsupported;

  /// `ENOLCK`: the kernel had no memory for a lock record, which passes, or a
  /// network filesystem has no lock service, which stays. One answer cannot
  /// tell the two apart.
  final int noLockRecord;

  /// `O_CLOEXEC`: the descriptor is closed in a process this one starts, so a
  /// child can never keep a lock alive.
  final int closeOnExec;

  /// `ENAMETOOLONG`: a name or a path over the limit the system keeps.
  final int pathTooLong;

  /// `ENOSPC`: the disk has no room left.
  final int noSpace;

  /// `EDQUOT`: the user is over the quota.
  final int overQuota;

  /// The error numbers that say the system cannot flush a folder above the
  /// bucket.
  final List<int> flushRefusals;

  /// The error numbers, besides `ENOENT`, of a new name in a folder that another
  /// call is removing at that moment. Each has other meanings too.
  final Set<int> folderGoing;

  /// The calling thread's error number, read right after a call. Each C
  /// library's accessor is looked up on its first call, never when a class is
  /// built.
  final int Function() errno;
}

/// `O_RDONLY` is 0 in `fcntl.h` on Linux, Android and Apple platforms.
const int openReadOnly = 0;

/// `O_RDWR` is 2 in `fcntl.h` on Linux, Android and Apple platforms.
const int openReadWrite = 2;

/// `LOCK_SH` in `sys/file.h`, the same on Linux, Android and Apple platforms.
const int lockShared = 1;

/// `LOCK_EX` in `sys/file.h`, the same on Linux, Android and Apple platforms.
const int lockExclusive = 2;

/// `LOCK_NB` in `sys/file.h`, the same on Linux, Android and Apple platforms.
const int lockNonBlocking = 4;

/// `LOCK_UN` in `sys/file.h`, the same on Linux, Android and Apple platforms.
const int lockUnlock = 8;

/// `EINTR`, the same on every platform here.
const int interrupted = 4;

/// `ENOENT`, "No such file or directory", on Linux, Android and Apple
/// platforms (`#define ENOENT 2`).
const int noSuchFile = 2;

/// `EROFS`, "Read-only file system", on Linux, Android and Apple platforms
/// (`#define EROFS 30`).
const int readOnlyFileSystem = 30;

/// `EXDEV`, "Cross-device link", on Linux, Android and Apple platforms
/// (`#define EXDEV 18`).
const int crossDevice = 18;

/// Bytes enough for a Darwin `struct stat`, which has 144. `st_dev` is its first
/// field, four bytes wide.
const int unixStatBytes = 256;

/// Where `st_nlink` is in a Darwin `struct stat`, in units of its own two bytes:
/// at byte 6, after `st_dev` and the two bytes of `st_mode`. The same for macOS
/// and iOS, on arm64 and x86_64.
const int unixStatLinksAt = 3;
