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

/// `ERROR_DELETE_PENDING`: the file is in the middle of being deleted
/// (winerror.h, code 303, 0x12F). Plan 1.3 gives 303.
const int windowsDeletePending = 303;

/// `ERROR_DIRECTORY_NOT_SUPPORTED`, "An operation is not supported on a
/// directory" (winerror.h, code 336, 0x150): the path is a folder. Plan 1.3
/// gives 336.
const int windowsDirectoryNotSupported = 336;

/// `ERROR_BAD_PATHNAME` (winerror.h, code 161): a path that names nothing,
/// which `GetFullPathNameW` answers when it cannot make the full path.
const int winErrorBadPathname = 161;

/// `ERROR_INVALID_FUNCTION` (winerror.h, code 1): the call is not one the
/// system knows. Plan 1.3 gives 1.
const int winErrorInvalidFunction = 1;

/// `ERROR_FILE_NOT_FOUND` (winerror.h, code 2). Plan 1.3 gives 2.
const int winErrorFileNotFound = 2;

/// `ERROR_PATH_NOT_FOUND` (winerror.h, code 3). Plan 1.3 gives 3.
const int winErrorPathNotFound = 3;

/// `ERROR_NOT_SUPPORTED` (winerror.h, code 50). Plan 1.3 gives 50.
const int winErrorNotSupported = 50;

/// `ERROR_INVALID_PARAMETER` (winerror.h, code 87). Plan 1.3 gives 87.
const int winErrorInvalidParameter = 87;

/// `ERROR_ALREADY_EXISTS` (winerror.h, code 183). Plan 1.3 gives 183.
const int winErrorAlreadyExists = 183;

/// `FILE_OPEN` disposition: open the file, and fail when it is missing
/// (`ntioapi.h`, phnt, value 1). Plan 1.3 gives 1.
const int win32FileOpen = 1;

/// `FILE_WRITE_THROUGH` create option (`wdm.h`, value 0x00000002), which
/// `CreateFileW` sets for `FILE_FLAG_WRITE_THROUGH`.
const int win32FileWriteThrough = 0x00000002;

/// `FILE_SEQUENTIAL_ONLY` create option (`ntifs.h`, value 0x00000004). Plan 1.3
/// gives 0x00000004.
const int win32FileSequentialOnly = 0x00000004;

/// `FILE_SYNCHRONOUS_IO_NONALERT` create option (`ntifs.h`, value
/// 0x00000020). Plan 1.3 gives 0x00000020.
const int win32FileSynchronousIoNonalert = 0x00000020;

/// `FILE_NON_DIRECTORY_FILE` create option (`ntifs.h`, value 0x00000040).
/// Plan 1.3 gives 0x00000040.
const int win32FileNonDirectoryFile = 0x00000040;

/// `FILE_OPEN_REPARSE_POINT` create option (`ntifs.h`, value 0x00200000).
/// Plan 1.3 gives 0x00200000.
const int win32FileOpenReparsePoint = 0x00200000;

/// `OBJ_CASE_INSENSITIVE` attribute of `OBJECT_ATTRIBUTES` (`ntdef.h`, value
/// 0x00000040). Plan 1.3 gives 0x00000040.
const int win32ObjCaseInsensitive = 0x00000040;

/// `FileStandardInformation`, the class of `NtQueryInformationFile` (`wdm.h`,
/// value 5). Plan 1.3 gives 5.
const int win32FileStandardInformationClass = 5;

/// `FileLinkInformation`, the class of `NtSetInformationFile` (`wdm.h`, value
/// 11). Plan 1.3 gives 11.
const int win32FileLinkInformationClass = 11;

/// `FileRenameInformationEx`, the class of `NtSetInformationFile`, from
/// Windows 10 version 1709 (`wdm.h`, value 65). Plan 1.3 gives 65.
const int win32FileRenameInformationExClass = 65;

/// `FileDispositionInformationEx`, the class of `NtSetInformationFile`, from
/// Windows 10 version 1709 (`wdm.h`, value 64).
const int win32FileDispositionInformationExClass = 64;

/// `FILE_DISPOSITION_DELETE` (`ntddk.h`): the file is to be deleted.
const int win32DispositionDelete = 0x00000001;

/// `FILE_DISPOSITION_POSIX_SEMANTICS` (`ntddk.h`): the name goes when the
/// handle that deletes is closed, whatever other handles are open.
const int win32DispositionPosixSemantics = 0x00000002;

/// Flags of `NtFlushBuffersFileEx` for a normal flush: the file data and its
/// metadata are written from the cache, and the storage's cache is synchronized
/// (Microsoft's NtFlushBuffersFileEx page, value 0). Plan 1.3 gives 0.
const int win32FlushFlagsNormal = 0;

/// The statuses cellar branches on, from Wine's `include/ntstatus.h`. Plan 1.3
/// gives each value; `RtlNtStatusToDosError` is not asked for these.
const int ntStatusNotImplemented = 0xC0000002;

/// `STATUS_INVALID_INFO_CLASS`, Wine `ntstatus.h`. Plan 1.3 gives 0xC0000003.
const int ntStatusInvalidInfoClass = 0xC0000003;

/// `STATUS_INVALID_PARAMETER`, Wine `ntstatus.h`. Plan 1.3 gives 0xC000000D.
const int ntStatusInvalidParameter = 0xC000000D;

/// `STATUS_INVALID_DEVICE_REQUEST`, Wine `ntstatus.h`. Plan 1.3 gives
/// 0xC0000010.
const int ntStatusInvalidDeviceRequest = 0xC0000010;

/// `STATUS_END_OF_FILE`, Wine `ntstatus.h`: the end of a read, not a failure.
/// Plan 1.3 gives 0xC0000011.
const int ntStatusEndOfFile = 0xC0000011;

/// `STATUS_ACCESS_DENIED`, Wine `ntstatus.h`. Plan 1.3 gives 0xC0000022.
const int ntStatusAccessDenied = 0xC0000022;

/// `STATUS_OBJECT_NAME_NOT_FOUND`, Wine `ntstatus.h`. Plan 1.3 gives
/// 0xC0000034.
const int ntStatusObjectNameNotFound = 0xC0000034;

/// `STATUS_OBJECT_NAME_COLLISION`, Wine `ntstatus.h`. Plan 1.3 gives
/// 0xC0000035.
const int ntStatusObjectNameCollision = 0xC0000035;

/// `STATUS_OBJECT_PATH_NOT_FOUND`, Wine `ntstatus.h`. Plan 1.3 gives
/// 0xC000003A.
const int ntStatusObjectPathNotFound = 0xC000003A;

/// `STATUS_SHARING_VIOLATION`, Wine `ntstatus.h`. Plan 1.3 gives 0xC0000043.
const int ntStatusSharingViolation = 0xC0000043;

/// `STATUS_FILE_LOCK_CONFLICT`, Wine `ntstatus.h`. Plan 1.3 gives 0xC0000054.
const int ntStatusFileLockConflict = 0xC0000054;

/// `STATUS_LOCK_NOT_GRANTED`, Wine `ntstatus.h`. Plan 1.3 gives 0xC0000055.
const int ntStatusLockNotGranted = 0xC0000055;

/// `STATUS_DELETE_PENDING`, Wine `ntstatus.h`. Plan 1.3 gives 0xC0000056.
const int ntStatusDeletePending = 0xC0000056;

/// `STATUS_FILE_IS_A_DIRECTORY`, Wine `ntstatus.h`. Plan 1.3 gives 0xC00000BA.
const int ntStatusFileIsADirectory = 0xC00000BA;

/// `STATUS_NOT_SUPPORTED`, Wine `ntstatus.h`. Plan 1.3 gives 0xC00000BB.
const int ntStatusNotSupported = 0xC00000BB;

/// The statuses that wait, of [win32OpenRefusals] and [win32ChangeRefusals]:
/// a sharing violation, a locked range and a file in the middle of being
/// deleted are what another handle answers while it holds the file. Plan
/// section 2 gives both sets.
const Set<int> win32OpenRefusals = {
  windowsSharingViolation,
  lockViolation,
  windowsDeletePending,
};

/// What a rename over a file and a delete wait for. Access denied is here: a
/// holder of the target answers it, and it cannot be told from a permission
/// failure. Plan section 2 gives this set.
const Set<int> win32ChangeRefusals = {
  windowsSharingViolation,
  windowsAccessDenied,
  windowsDeletePending,
};

/// The share mode of every open: read, write and delete (plan 1.4). Each
/// access, share and option value of section 1.4 is the sum of the named
/// constants above.
const int win32ShareAll = win32ShareRead | win32ShareWrite | win32ShareDelete;

/// The options of a read and of a stream: synchronous, not a folder, and
/// sequential (plan 1.4, line 101: 0x64).
const int win32ReadOptions =
    win32FileSynchronousIoNonalert |
    win32FileNonDirectoryFile |
    win32FileSequentialOnly;

/// The options of a flush and of a rename's source (plan 1.4, lines 102 and
/// 103: 0x60).
const int win32FlushOptions =
    win32FileSynchronousIoNonalert | win32FileNonDirectoryFile;

/// The options of a delete in place: synchronous, not a folder, not followed
/// through a reparse point, and written through.
const int win32DeleteOptions =
    win32FileWriteThrough |
    win32FileSynchronousIoNonalert |
    win32FileNonDirectoryFile |
    win32FileOpenReparsePoint;

/// The options of a hard link's source: synchronous, and not followed through
/// a reparse point (plan 1.4, line 104: 0x00200020).
const int win32LinkOptions =
    win32FileSynchronousIoNonalert | win32FileOpenReparsePoint;

/// The buffer of the full path, in characters, before it grows to the answer
/// (plan 1.6, line 132).
const int win32FullPathBuffer = 520;

/// The longest NT path, in characters: its `UNICODE_STRING` holds at most
/// 65,535 bytes, which is this many UTF-16 units (plan 1.2, line 49).
const int win32NtPathLimit = 32767;
