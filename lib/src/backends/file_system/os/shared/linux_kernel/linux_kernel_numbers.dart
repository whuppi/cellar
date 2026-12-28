import 'package:cellar/src/backends/file_system/os/shared/unix/unix_numbers.dart';

/// `ENOSPC`, "No space left on device" (`asm-generic/errno-base.h`: `#define ENOSPC 28`).
const int linuxNoSpace = 28;

/// `EDQUOT`, "Quota exceeded" (`asm-generic/errno.h`: `#define EDQUOT 122`).
const int linuxOverQuota = 122;

/// `EPERM`, `EACCES`, `EINVAL`, `EROFS` and `EOPNOTSUPP` (= `ENOTSUP`) on Linux
/// and Android (`asm-generic/errno-base.h`, `errno.h`).
const List<int> linuxFlushRefusals = [1, 13, 22, 30, 95];

/// `ENAMETOOLONG`, "File name too long" (`asm-generic/errno-base.h`: `#define ENAMETOOLONG 36`).
const int pathTooLongLinux = 36;

/// The asm-generic table of Linux and Android, read through [errno], which is
/// the one C library accessor of the system the class runs on.
UnixNumbers linuxKernelNumbersWith(int Function() errno) => UnixNumbers(
  wouldBlock: 11, // EWOULDBLOCK, the same number as EAGAIN
  unsupported: const {
    38, // ENOSYS
    95, // EOPNOTSUPP
  },
  noLockRecord: 37, // ENOLCK
  closeOnExec: 0x80000, // O_CLOEXEC
  pathTooLong: pathTooLongLinux,
  noSpace: linuxNoSpace,
  overQuota: linuxOverQuota,
  flushRefusals: linuxFlushRefusals,
  // open(2), mkdir(2) and rename(2) give ENOENT to a missing folder, and the
  // first two give EINVAL to a name the filesystem refuses.
  folderGoing: const {},
  errno: errno,
);
