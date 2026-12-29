/// The native calls of the Windows port and their signatures, and what every one
/// of them starts and ends with: the NT path of a file, its open and its close.
/// The file calls are NT calls from `ntdll.dll`, which answer a status: it tells
/// a permission failure, a file being deleted and a folder apart, where Win32
/// merges them into one code. `kernel32.dll` gives the full path of a name, and
/// closes the lock of an isolate that is gone.
///
/// No call here reads `GetLastError`. It is a second call, the VM can run
/// between the two, and it then answers 0 in some cases.
///
/// Each library and symbol is resolved on its first call.
library;

import 'dart:ffi';
import 'dart:io';

import 'package:cellar/src/backends/file_system/os/platform/windows/win32_nt_status.dart';
import 'package:cellar/src/backends/file_system/os/platform/windows/win32_nt_structs.dart';
import 'package:cellar/src/backends/file_system/os/platform/windows/win32_numbers.dart';
import 'package:cellar/src/backends/file_system/os/platform/windows/windows_file_system_os.dart'
    show winApiPath;
import 'package:ffi/ffi.dart';

/// The NT path of [path] as the native calls take it: the full path that
/// `GetFullPathNameW` gives, unless the path is in the `\\?\` form already.
String ntPathFor(String path, NtOperation operation) {
  final native = winApiPath(path);
  final full = native.startsWith(r'\\?\')
      ? native
      : _fullPathOf(native, operation);
  return ntPathOf(full);
}

/// The full path of [path] by `GetFullPathNameW`, which normalizes it the way
/// Windows does for any path it is given. Its buffer
/// starts at [win32FullPathBuffer] characters and grows to the answer.
String _fullPathOf(String path, NtOperation operation) {
  final name = path.toNativeUtf16();
  try {
    var size = win32FullPathBuffer;
    while (true) {
      final buffer = calloc<Uint16>(size);
      try {
        final needed = _getFullPathNameW(
          name,
          size,
          buffer.cast<Utf16>(),
          nullptr,
        );
        if (needed == 0) {
          throw FileSystemException(
            '${operation.name} failed',
            path,
            const OSError('GetFullPathNameW failed', winErrorBadPathname),
          );
        }
        if (needed <= size) {
          return buffer.cast<Utf16>().toDartString(length: needed);
        }
        size = needed;
      } finally {
        calloc.free(buffer);
      }
    }
  } finally {
    calloc.free(name);
  }
}

/// Opens [path] by its NT path with [access] and [options], and returns its
/// handle. A failure throws [ntFailure] of [operation] with the file's path.
/// With [systemCode], the failure has the system's own code for its status.
int openNtFile(
  NtOperation operation,
  String path,
  int access,
  int options, {
  int share = win32ShareAll,
  int disposition = win32FileOpen,
  bool systemCode = false,
}) {
  final ntPath = ntPathFor(path, operation);
  if (ntPath.length > win32NtPathLimit) {
    throw FileSystemException(
      '${operation.name} failed',
      path,
      const OSError('the path is too long', filenameExceedsRange),
    );
  }
  final units = calloc<Uint16>(ntPath.length);
  final text = calloc<UnicodeString>();
  final attributes = calloc<ObjectAttributes>();
  final block = calloc<IoStatusBlock>();
  final handle = calloc<IntPtr>();
  try {
    for (var i = 0; i < ntPath.length; i++) {
      units[i] = ntPath.codeUnitAt(i);
    }
    text.ref
      ..length = ntPath.length * 2
      ..maximumLength = ntPath.length * 2
      ..buffer = units.cast<Utf16>();
    attributes.ref
      ..length = sizeOf<ObjectAttributes>()
      ..rootDirectory = 0
      ..objectName = text
      ..attributes = win32ObjCaseInsensitive
      ..securityDescriptor = nullptr
      ..securityQualityOfService = nullptr;
    final status = ntCreateFile(
      handle,
      access,
      attributes,
      block,
      nullptr,
      win32AttributeNormal,
      share,
      disposition,
      options,
      nullptr,
      0,
    );
    if (status < 0) {
      throw ntFailure(operation, path, status, systemCode: systemCode);
    }
    return handle.value;
  } finally {
    calloc
      ..free(units)
      ..free(text)
      ..free(attributes)
      ..free(block)
      ..free(handle);
  }
}

/// Closes an NT handle. Its status is not read: a close has nothing to report.
void closeNtHandle(int handle) => _ntClose(handle);

final DynamicLibrary _ntdll = DynamicLibrary.open('ntdll.dll');

/// The NT calls and their signatures (phnt `ntioapi.h`, `ntrtl.h`).
typedef _NtCreateFileNative = Int32 Function(
  Pointer<IntPtr>,
  Uint32,
  Pointer<ObjectAttributes>,
  Pointer<IoStatusBlock>,
  Pointer<Int64>,
  Uint32,
  Uint32,
  Uint32,
  Uint32,
  Pointer<Void>,
  Uint32,
);

/// `NtCreateFile` as Dart calls it.
typedef NtCreateFileDart = int Function(
  Pointer<IntPtr>,
  int,
  Pointer<ObjectAttributes>,
  Pointer<IoStatusBlock>,
  Pointer<Int64>,
  int,
  int,
  int,
  int,
  Pointer<Void>,
  int,
);

/// `NtCreateFile`.
final NtCreateFileDart ntCreateFile = _ntdll
    .lookupFunction<_NtCreateFileNative, NtCreateFileDart>('NtCreateFile');

typedef _NtReadFileNative = Int32 Function(
  IntPtr,
  IntPtr,
  Pointer<Void>,
  Pointer<Void>,
  Pointer<IoStatusBlock>,
  Pointer<Uint8>,
  Uint32,
  Pointer<Int64>,
  Pointer<Uint32>,
);

/// `NtReadFile` as Dart calls it.
typedef NtReadFileDart = int Function(
  int,
  int,
  Pointer<Void>,
  Pointer<Void>,
  Pointer<IoStatusBlock>,
  Pointer<Uint8>,
  int,
  Pointer<Int64>,
  Pointer<Uint32>,
);

/// `NtReadFile`.
final NtReadFileDart ntReadFile = _ntdll
    .lookupFunction<_NtReadFileNative, NtReadFileDart>('NtReadFile');

typedef _NtInformationNative = Int32 Function(
  IntPtr,
  Pointer<IoStatusBlock>,
  Pointer<Void>,
  Uint32,
  Int32,
);

/// The two calls for the information of a file, as Dart calls them.
typedef NtInformationDart = int Function(
  int,
  Pointer<IoStatusBlock>,
  Pointer<Void>,
  int,
  int,
);

/// `NtQueryInformationFile`.
final NtInformationDart ntQueryInformationFile = _ntdll
    .lookupFunction<_NtInformationNative, NtInformationDart>(
      'NtQueryInformationFile',
    );

/// `NtSetInformationFile`.
final NtInformationDart ntSetInformationFile = _ntdll
    .lookupFunction<_NtInformationNative, NtInformationDart>(
      'NtSetInformationFile',
    );

typedef _NtLockFileNative = Int32 Function(
  IntPtr,
  IntPtr,
  Pointer<Void>,
  Pointer<Void>,
  Pointer<IoStatusBlock>,
  Pointer<Int64>,
  Pointer<Int64>,
  Uint32,
  Uint8,
  Uint8,
);

/// `NtLockFile` as Dart calls it.
typedef NtLockFileDart = int Function(
  int,
  int,
  Pointer<Void>,
  Pointer<Void>,
  Pointer<IoStatusBlock>,
  Pointer<Int64>,
  Pointer<Int64>,
  int,
  int,
  int,
);

/// `NtLockFile`.
final NtLockFileDart ntLockFile = _ntdll
    .lookupFunction<_NtLockFileNative, NtLockFileDart>('NtLockFile');

typedef _NtUnlockFileNative = Int32 Function(
  IntPtr,
  Pointer<IoStatusBlock>,
  Pointer<Int64>,
  Pointer<Int64>,
  Uint32,
);

/// `NtUnlockFile` as Dart calls it.
typedef NtUnlockFileDart = int Function(
  int,
  Pointer<IoStatusBlock>,
  Pointer<Int64>,
  Pointer<Int64>,
  int,
);

/// `NtUnlockFile`.
final NtUnlockFileDart ntUnlockFile = _ntdll
    .lookupFunction<_NtUnlockFileNative, NtUnlockFileDart>('NtUnlockFile');

final int Function(int) _ntClose = _ntdll
    .lookupFunction<Int32 Function(IntPtr), int Function(int)>('NtClose');

/// `NtFlushBuffersFileEx`.
final int Function(int, int, Pointer<Void>, int, Pointer<Void>)
ntFlushBuffersFileEx = _ntdll
    .lookupFunction<
      Int32 Function(IntPtr, Uint32, Pointer<Void>, Uint32, Pointer<Void>),
      int Function(int, int, Pointer<Void>, int, Pointer<Void>)
    >('NtFlushBuffersFileEx');

/// `CloseHandle`, as what a [NativeFinalizer] calls with a handle.
final Pointer<NativeFinalizerFunction> closeHandle = _kernel32.lookup(
  'CloseHandle',
);

final DynamicLibrary _kernel32 = DynamicLibrary.open('kernel32.dll');

final int Function(Pointer<Utf16>, int, Pointer<Utf16>, Pointer<Pointer<Utf16>>)
_getFullPathNameW = _kernel32
    .lookupFunction<
      Uint32 Function(
        Pointer<Utf16>,
        Uint32,
        Pointer<Utf16>,
        Pointer<Pointer<Utf16>>,
      ),
      int Function(Pointer<Utf16>, int, Pointer<Utf16>, Pointer<Pointer<Utf16>>)
    >('GetFullPathNameW');
