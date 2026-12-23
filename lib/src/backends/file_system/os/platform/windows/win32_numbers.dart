/// The Win32 numbers the Windows port uses: the error codes it reads, the
/// access and share flags of the calls, the rename layout and the path limit.
/// Each is the value of the header named beside it.
library;

/// `ERROR_SHARING_VIOLATION`, "The process cannot access the file because
/// it is being used by another process." (Win32 system error code 32, 0x20,
/// in `winerror.h`).
const int windowsSharingViolation = 32;

/// `ERROR_ACCESS_DENIED`, "Access is denied." (Win32 system error code 5,
/// 0x5, in `winerror.h`): what a rename over a file answers while another
/// handle has that file open, and also what a permission failure answers.
const int windowsAccessDenied = 5;

/// The longest path given to the Windows API as it is. `MAX_PATH` is 260 with
/// the closing zero, and a folder's path must leave room for a name of 12.
const int win32LongestPlainPath = 247;

/// `FLUSH_FLAGS_NO_SYNC` in Windows' `ntioapi.h`: file data and metadata are
/// written from the file cache, without synchronizing the storage's cache.
const int win32FlushFlagsNoSync = 0x00000002;

/// `FILE_BEGIN`, the origin of a seek (`winbase.h`).
const int win32FileBegin = 0;

// Values from `winnt.h`, `fileapi.h` and `winbase.h`.
/// `DELETE` access right (`winnt.h`).
const int win32DeleteAccess = 0x00010000;

/// `SYNCHRONIZE` access right (`winnt.h`).
const int win32Synchronize = 0x00100000;

/// `GENERIC_WRITE` (`winnt.h`).
const int win32GenericWrite = 0x40000000;

/// `GENERIC_READ` (`winnt.h`).
const int win32GenericRead = 0x80000000;

/// `FILE_SHARE_READ` (`fileapi.h`).
const int win32ShareRead = 0x1;

/// `FILE_SHARE_WRITE` (`fileapi.h`).
const int win32ShareWrite = 0x2;

/// `FILE_SHARE_DELETE` (`fileapi.h`).
const int win32ShareDelete = 0x4;

/// `OPEN_EXISTING` disposition (`fileapi.h`).
const int win32OpenExisting = 3;

/// `FILE_ATTRIBUTE_NORMAL` (`fileapi.h`).
const int win32AttributeNormal = 0x80;

/// `FILE_FLAG_SEQUENTIAL_SCAN` (`fileapi.h`).
const int win32SequentialScan = 0x08000000;

/// `INVALID_HANDLE_VALUE` (`handleapi.h`).
const int win32InvalidHandle = -1;

/// `FileRenameInfoEx` in `FILE_INFO_BY_HANDLE_CLASS`.
const int win32FileRenameInfoEx = 22;

/// `FILE_RENAME_FLAG_REPLACE_IF_EXISTS` (`winbase.h`).
const int win32RenameReplaceIfExists = 0x1;

/// `FILE_RENAME_FLAG_POSIX_SEMANTICS` (`winbase.h`).
const int win32RenamePosixSemantics = 0x2;

/// The offset of the name length in `FILE_RENAME_INFO`.
const int win32RenameLengthOffset = 16;

/// The offset of the name in `FILE_RENAME_INFO`.
const int win32RenameNameOffset = 20;

/// `ERROR_DISK_FULL`, "There is not enough space on the disk." (Win32
/// system error code 112, 0x70, in `winerror.h`).
const int diskFull = 112;

/// `ERROR_HANDLE_DISK_FULL`, "The disk is full." (Win32 system error code
/// 39, 0x27, in `winerror.h`).
const int handleDiskFull = 39;

/// `ERROR_WRITE_PROTECT`, "The media is write protected." (Win32 system error
/// code 19, 0x13, in `winerror.h`), what a read-only volume answers.
const int writeProtect = 19;

/// `ERROR_NOT_SAME_DEVICE`, "The system cannot move the file to a different
/// disk drive." (Win32 system error code 17, 0x11, in `winerror.h`).
const int notSameDevice = 17;

/// `ERROR_FILENAME_EXCED_RANGE`, "The filename or extension is too long",
/// 206 (winerror.h).
const int filenameExceedsRange = 206;

/// `ERROR_BUFFER_OVERFLOW`, "The file name is too long", 111 (winerror.h),
/// which a name over 255 characters answers.
const int bufferOverflow = 111;

/// `ERROR_LOCK_VIOLATION`, "The process cannot access the file because
/// another process has locked a portion of the file." (Win32 system error
/// code 33, 0x21, in `winerror.h`).
const int lockViolation = 33;

/// The answers of Windows to "is it there?" for a path that can name nothing:
/// `ERROR_INVALID_NAME` (123), `ERROR_BAD_PATHNAME` (161), and
/// `ERROR_DIRECTORY` (267), which a path below a FILE gets. Every other system
/// answers no, so this one does too (winerror.h).
const Set<int> win32NamesNothing = {123, 161, 267};
