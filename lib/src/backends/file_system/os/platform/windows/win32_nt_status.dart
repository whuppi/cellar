/// What an NT call answers when it fails: the status cellar branches on, the
/// Win32 code that status gives, the failure a call throws, and the NT path
/// of a file.
library;

import 'dart:ffi';
import 'dart:io';

import 'package:cellar/src/backends/file_system/os/platform/windows/win32_numbers.dart';

/// The NT call a failure belongs to. Its name starts the message of the
/// failure: `NtOperation.open` gives "open failed", the text a user reads.
enum NtOperation {
  /// Opening a file by its name.
  open,

  /// Reading a file, or asking its size.
  read,

  /// Renaming a file over another.
  rename,

  /// Making a second name of a file.
  link,

  /// Flushing a file's data to the disk.
  flush,

  /// Deleting a file.
  delete,

  /// Locking a byte of a file, or giving the lock up.
  lock,
}

/// The status as an unsigned number, for comparison with the statuses
/// cellar names (Microsoft's "Using NTSTATUS values": a failure is negative).
int unsignedNtStatus(int status) => status & 0xFFFFFFFF;

/// The NT path of [full], an absolute Windows path with `\`:
/// `\\?\` and `\\.\` become `\??\`, a server and share becomes
/// `\??\UNC\`, a drive path gets `\??\` in front. Any other path is an
/// [ArgumentError].
String ntPathOf(String full) {
  if (full.startsWith(r'\\?\') || full.startsWith(r'\\.\')) {
    return r'\??\' + full.substring(4);
  }
  if (full.startsWith(r'\\')) {
    if (full.length <= 2) {
      throw ArgumentError.value(full, 'full', 'is no absolute path');
    }
    return r'\??\UNC\' + full.substring(2);
  }
  final isDrive =
      full.length >= 3 &&
      _isLetter(full.codeUnitAt(0)) &&
      full[1] == ':' &&
      full[2] == r'\';
  if (isDrive) return r'\??\' + full;
  throw ArgumentError.value(full, 'full', 'is no absolute path');
}

bool _isLetter(int unit) =>
    (unit >= 0x41 && unit <= 0x5A) || (unit >= 0x61 && unit <= 0x7A);

/// The Win32 code cellar gives each status it branches on.
/// `STATUS_END_OF_FILE` has none: it is the end of a read, not a failure.
const Map<int, int> _statusCodes = {
  ntStatusNotImplemented: winErrorInvalidFunction,
  ntStatusInvalidInfoClass: winErrorInvalidParameter,
  ntStatusInvalidParameter: winErrorInvalidParameter,
  ntStatusInvalidDeviceRequest: winErrorInvalidFunction,
  ntStatusAccessDenied: windowsAccessDenied,
  ntStatusObjectNameNotFound: winErrorFileNotFound,
  ntStatusObjectNameCollision: winErrorAlreadyExists,
  ntStatusObjectPathNotFound: winErrorPathNotFound,
  ntStatusSharingViolation: windowsSharingViolation,
  ntStatusFileLockConflict: lockViolation,
  ntStatusLockNotGranted: lockViolation,
  ntStatusDeletePending: windowsDeletePending,
  ntStatusFileIsADirectory: windowsDirectoryNotSupported,
  ntStatusNotSupported: winErrorNotSupported,
};

final DynamicLibrary _ntdll = DynamicLibrary.open('ntdll.dll');

final int Function(int) _rtlNtStatusToDosError = _ntdll
    .lookupFunction<Uint32 Function(Int32), int Function(int)>(
      'RtlNtStatusToDosError',
    );

/// The failure a failed NT call throws, for the call [operation] and the file
/// [path]. The message is the operation's name with "failed"; the [OSError]
/// carries the status as `NTSTATUS 0x<8 hex digits>`. The code is cellar's own
/// for a status in the table; any other status takes the code that [toDos]
/// answers, which gets the status as an unsigned number, and by default is the
/// system's `RtlNtStatusToDosError`. With [systemCode], no status takes a code
/// of cellar's own.
FileSystemException ntFailure(
  NtOperation operation,
  String path,
  int status, {
  int Function(int)? toDos,
  bool systemCode = false,
}) {
  final unsigned = unsignedNtStatus(status);
  final own = systemCode ? null : _statusCodes[unsigned];
  final code = own ?? (toDos ?? _systemDosCode)(unsigned);
  final hex = unsigned.toRadixString(16).toUpperCase().padLeft(8, '0');
  return FileSystemException(
    '${operation.name} failed',
    path,
    OSError('NTSTATUS 0x$hex', code),
  );
}

/// Whether the answer [status] of `NtLockFile` for the file [path] is a lock:
/// true when it is granted, false when another holds it in the way. Any other
/// status throws the failure `dart:io` gives a lock. `STATUS_PENDING` is one of
/// them: the handle is synchronous, so a lock that is still to come is not one
/// to work under. [toDos] is as [ntFailure] takes it.
bool ntLockGranted(String path, int status, {int Function(int)? toDos}) {
  if (status == ntStatusSuccess) return true;
  final failure = ntFailure(
    NtOperation.lock,
    path,
    status,
    toDos: toDos,
    systemCode: true,
  );
  if (failure.osError!.errorCode == lockViolation) return false;
  throw asDartIoFailure('lock failed', failure);
}

/// [failure] with the message [message] and of the type `dart:io` gives its
/// code on Windows (`FileSystemException._fromOSError` in the SDK's
/// `sdk/lib/io/file.dart`), for a call that took the place of one of
/// `dart:io`'s.
FileSystemException asDartIoFailure(
  String message,
  FileSystemException failure,
) {
  final path = failure.path!;
  final OSError(message: status, errorCode: code) = failure.osError!;
  return switch (code) {
    5 ||
    16 ||
    19 ||
    24 ||
    32 ||
    33 ||
    65 ||
    108 => PathAccessException(path, OSError(status, code), message),
    80 || 183 => PathExistsException(path, OSError(status, code), message),
    2 ||
    3 ||
    15 ||
    18 ||
    53 ||
    67 ||
    123 ||
    161 ||
    206 => PathNotFoundException(path, OSError(status, code), message),
    _ => FileSystemException(message, path, OSError(status, code)),
  };
}

int _systemDosCode(int unsigned) => _rtlNtStatusToDosError(
  unsigned >= 0x80000000 ? unsigned - 0x100000000 : unsigned,
);
