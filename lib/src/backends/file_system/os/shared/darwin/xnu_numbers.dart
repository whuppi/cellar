import 'package:cellar/src/backends/file_system/os/shared/darwin/darwin_errno.dart';
import 'package:cellar/src/backends/file_system/os/shared/unix/unix_numbers.dart';

/// The numbers of XNU, the kernel of macOS and iOS (xnu `bsd/sys/errno.h` and
/// `bsd/sys/fcntl.h`).
const UnixNumbers xnuNumbers = UnixNumbers(
  wouldBlock: 35, // EWOULDBLOCK, the same number as EAGAIN
  unsupported: {
    45, // ENOTSUP
    78, // ENOSYS
    102, // EOPNOTSUPP
  },
  noLockRecord: 77, // ENOLCK
  closeOnExec: 0x1000000, // O_CLOEXEC
  pathTooLong: xnuPathTooLong,
  noSpace: xnuNoSpace,
  overQuota: xnuOverQuota,
  flushRefusals: xnuFlushRefusals,
  folderGoing: {xnuInvalidArgument},
  errno: darwinErrno,
);

/// `ENOSPC`, "No space left on device" (`#define ENOSPC 28`).
const int xnuNoSpace = 28;

/// `EDQUOT`, "Disc quota exceeded" (`#define EDQUOT 69`).
const int xnuOverQuota = 69;

/// `EINVAL`, "Invalid argument" (`#define EINVAL 22`). Measured on macOS 27.3 with
/// APFS, no page says it: a file or a folder made in a folder, linked into it or
/// renamed into it while another process removes that folder fails with this
/// number at times, and with `ENOENT` at others; the folder is then gone.
const int xnuInvalidArgument = 22;

/// `EPERM` 1, `EACCES` 13, `EINVAL` 22, `ENOTTY` 25, `EROFS` 30, `ENOTSUP` 45 and
/// `EOPNOTSUPP` 102 on Apple platforms.
const List<int> xnuFlushRefusals = [1, 13, 22, 25, 30, 45, 102];

/// `ENAMETOOLONG`, "File name too long" (`#define ENAMETOOLONG 63`).
const int xnuPathTooLong = 63;

/// `ENOATTR` (`#define ENOATTR 93`): the errno of removing an absent extended
/// attribute on iOS and macOS.
const int xnuEnoattr = 93;

/// `F_GETPATH`, `#define F_GETPATH 50` in XNU's `bsd/sys/fcntl.h`.
const int xnuFcntlGetPath = 50;

/// `MAXPATHLEN`, the bytes `F_GETPATH` may write (`bsd/sys/param.h`, 1024).
const int xnuMaxPathBytes = 1024;

/// `F_FULLFSYNC`, `#define F_FULLFSYNC 51` in XNU's `bsd/sys/fcntl.h`.
const int xnuFcntlFullFsync = 51;

/// `F_BARRIERFSYNC`, `#define F_BARRIERFSYNC 85` in XNU's `bsd/sys/fcntl.h`.
const int xnuFcntlBarrierFsync = 85;
