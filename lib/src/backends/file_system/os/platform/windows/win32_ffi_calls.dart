/// The Windows calls beyond `dart:io`, through `dart:ffi`. The file calls are
/// NT calls from `ntdll.dll`, which answer a status: it tells a permission
/// failure, a file being deleted and a folder apart, where Win32 merges them
/// into one code. `kernel32.dll` gives the full path of a name. The structs
/// are in win32_nt_structs.dart and the statuses and failures in
/// win32_nt_status.dart. Nothing is looked up when a [Win32FfiCalls] is built:
/// each library and symbol is resolved on its first call.
library;

import 'dart:ffi';
import 'dart:io';
import 'dart:math' show max, min;
import 'dart:typed_data';

import 'package:cellar/src/backends/file_system/os/helper_isolate.dart' as io;
import 'package:cellar/src/backends/file_system/os/platform/windows/retry_while_shared.dart';
import 'package:cellar/src/backends/file_system/os/platform/windows/win32_calls.dart';
import 'package:cellar/src/backends/file_system/os/platform/windows/win32_nt_status.dart';
import 'package:cellar/src/backends/file_system/os/platform/windows/win32_nt_structs.dart';
import 'package:cellar/src/backends/file_system/os/platform/windows/win32_numbers.dart';
import 'package:cellar/src/backends/file_system/os/platform/windows/windows_file_system_os.dart'
    show winApiPath;
import 'package:ffi/ffi.dart';

/// The real Windows calls: every one runs on the helper isolate, as the port
/// did before its calls were passed in.
final class Win32FfiCalls implements Win32Calls {
  /// Creates the real calls, running them on [helperIsolate].
  Win32FfiCalls({io.HelperIsolate? helperIsolate})
    : _helperIsolate = helperIsolate ?? io.helperIsolate;

  final io.HelperIsolate _helperIsolate;

  @override
  Future<void> flushNoSync(String path) async {
    if (!await File(path).exists()) {
      throw FileSystemException(
        'flush failed: no such file',
        path,
        const OSError('no such file', winErrorFileNotFound),
      );
    }
    await _helperIsolate.run(() => _flushNative(path, win32FlushFlagsNoSync));
  }

  @override
  Future<void> flushSync(String path) async {
    if (!await File(path).exists()) {
      throw FileSystemException(
        'flush failed: no such file',
        path,
        const OSError('no such file', winErrorFileNotFound),
      );
    }
    await _helperIsolate.run(() => _flushNative(path, win32FlushFlagsNormal));
  }

  @override
  Future<Uint8List> readBytes(String path, {int start = 0, int? length}) =>
      _helperIsolate.run(
        () => _readBytesNative(path, start: start, length: length),
      );

  @override
  Stream<List<int>> openRead(String path) =>
      _readSharingDelete(path, _helperIsolate);

  @override
  Future<void> replaceWithPosixSemantics(String fromPath, String toPath) =>
      _helperIsolate.run(
        () => _replaceWithPosixSemanticsNative(fromPath, toPath),
      );

  @override
  Future<void> deleteWithPosixSemantics(String path) =>
      _helperIsolate.run(() => _deleteWithPosixSemanticsNative(path));

  @override
  Future<void> createHardLink(String existingPath, String linkPath) =>
      _helperIsolate.run(() => _createHardLinkNative(existingPath, linkPath));
}

/// The bytes one `NtReadFile` call asks for, the size `dart:io` reads by.
const int _readChunk = 65536;

/// Reads the whole file at [path] or the part of it from [start] of [length]
/// bytes, by its NT handle. A read stops at the end of the file.
Uint8List _readBytesNative(String path, {required int start, int? length}) {
  final handle = _openNative(
    NtOperation.open,
    path,
    win32GenericRead | win32Synchronize,
    win32ReadOptions,
  );
  final info = calloc<FileStandardInformation>();
  final block = calloc<IoStatusBlock>();
  final offset = calloc<Int64>();
  final buffer = calloc<Uint8>(_readChunk);
  try {
    final status = _ntQueryInformationFile(
      handle,
      block,
      info.cast(),
      sizeOf<FileStandardInformation>(),
      win32FileStandardInformationClass,
    );
    if (status < 0) throw ntFailure(NtOperation.read, path, status);
    final available = max(0, info.ref.endOfFile - start);
    final wanted = length == null ? available : min(length, available);
    final bytes = Uint8List(wanted);
    var got = 0;
    while (got < wanted) {
      offset.value = start + got;
      final read = _ntReadFile(
        handle,
        0,
        nullptr,
        nullptr,
        block,
        buffer,
        min(_readChunk, wanted - got),
        offset,
        nullptr,
      );
      if (unsignedNtStatus(read) == ntStatusEndOfFile) break;
      if (read < 0) throw ntFailure(NtOperation.read, path, read);
      final count = block.ref.information;
      if (count == 0) break;
      bytes.setRange(got, got + count, buffer.asTypedList(count));
      got += count;
    }
    return got == wanted ? bytes : bytes.sublist(0, got);
  } finally {
    calloc
      ..free(info)
      ..free(block)
      ..free(offset)
      ..free(buffer);
    _closeNative(handle);
  }
}

/// Flushes the file at [path] with [flags]: a normal flush is 0 and
/// `FLUSH_FLAGS_NO_SYNC` is 2 (plan 1.3).
void _flushNative(String path, int flags) {
  final handle = _openNative(
    NtOperation.flush,
    path,
    win32GenericWrite | win32Synchronize,
    win32FlushOptions,
  );
  final block = calloc<IoStatusBlock>();
  try {
    final status = _ntFlushBuffersFileEx(
      handle,
      flags,
      nullptr,
      0,
      block.cast(),
    );
    if (status < 0) throw ntFailure(NtOperation.flush, path, status);
  } finally {
    calloc.free(block);
    _closeNative(handle);
  }
}

/// Renames the file at [fromPath] over [toPath] with POSIX semantics, and
/// flushes the renamed file. A refusal of the rename throws its status's code,
/// and a failed flush a [RenameNotFlushed]: nothing else puts the new name on
/// the disk.
void _replaceWithPosixSemanticsNative(String fromPath, String toPath) {
  final handle = _openNative(
    NtOperation.open,
    fromPath,
    win32DeleteAccess | win32Synchronize | win32GenericWrite,
    win32FlushOptions,
  );
  final block = calloc<IoStatusBlock>();
  try {
    _setNameInformation(
      handle,
      block,
      path: fromPath,
      target: toPath,
      infoClass: win32FileRenameInformationExClass,
      replaceFlags: win32RenameReplaceIfExists | win32RenamePosixSemantics,
      operation: NtOperation.rename,
    );
    final status = _ntFlushBuffersFileEx(
      handle,
      win32FlushFlagsNormal,
      nullptr,
      0,
      block.cast(),
    );
    if (status < 0) {
      throw RenameNotFlushed(ntFailure(NtOperation.flush, toPath, status));
    }
  } finally {
    calloc.free(block);
    _closeNative(handle);
  }
}

/// Deletes the file at [path] with POSIX semantics through a written-through
/// handle. The name goes when the handle closes, so the close is part of the
/// delete. Microsoft of the flag: "A write-through request via
/// FILE_FLAG_WRITE_THROUGH also causes NTFS to flush any metadata changes, such
/// as a time stamp update or a rename operation, that result from processing
/// the request" (the CreateFileW page).
void _deleteWithPosixSemanticsNative(String path) {
  final handle = _openNative(
    NtOperation.delete,
    path,
    win32DeleteAccess | win32Synchronize,
    win32DeleteOptions,
  );
  final block = calloc<IoStatusBlock>();
  final flags = calloc<Uint32>();
  try {
    flags.value = win32DispositionDelete | win32DispositionPosixSemantics;
    final status = _ntSetInformationFile(
      handle,
      block,
      flags.cast(),
      sizeOf<Uint32>(),
      win32FileDispositionInformationExClass,
    );
    if (status < 0) throw ntFailure(NtOperation.delete, path, status);
  } finally {
    calloc
      ..free(block)
      ..free(flags);
    _closeNative(handle);
  }
}

/// Makes [linkPath] a second name of [existingPath]. When the source is not
/// there, the failure is a [PathNotFoundException]; any other failure is a
/// [FileSystemException] of the link.
void _createHardLinkNative(String existingPath, String linkPath) {
  final handle = _openLinkSource(existingPath, linkPath);
  final block = calloc<IoStatusBlock>();
  try {
    _setNameInformation(
      handle,
      block,
      path: linkPath,
      target: linkPath,
      infoClass: win32FileLinkInformationClass,
      replaceFlags: 0,
      operation: NtOperation.link,
    );
  } finally {
    calloc.free(block);
    _closeNative(handle);
  }
}

/// The handle of the source of a link. A source that is not found is the one
/// failure a caller treats differently, so it keeps the [PathNotFoundException].
int _openLinkSource(String existingPath, String linkPath) {
  try {
    return _openNative(
      NtOperation.open,
      existingPath,
      win32Synchronize,
      win32LinkOptions,
    );
  } on FileSystemException catch (error, stack) {
    final code = error.osError?.errorCode;
    final osError = error.osError!;
    if (code == winErrorFileNotFound || code == winErrorPathNotFound) {
      throw PathNotFoundException(
        existingPath,
        OSError(osError.message, osError.errorCode),
        'link failed',
      );
    }
    Error.throwWithStackTrace(
      FileSystemException(
        'link failed',
        linkPath,
        OSError(osError.message, osError.errorCode),
      ),
      stack,
    );
  }
}

/// Sets the rename or link information of [handle] to name [target], an NT
/// path. The buffer is plan 1.5's: the flags, a zero root folder, the name's
/// length in bytes at 16, and the name at 20. A failure is [operation]'s.
void _setNameInformation(
  int handle,
  Pointer<IoStatusBlock> block, {
  required String path,
  required String target,
  required int infoClass,
  required int replaceFlags,
  required NtOperation operation,
}) {
  final name = _ntPathFor(target, operation).codeUnits;
  final bytes = win32RenameNameOffset + name.length * 2;
  final info = calloc<Uint8>(bytes);
  try {
    final data = ByteData.sublistView(info.asTypedList(bytes));
    if (infoClass == win32FileRenameInformationExClass) {
      data.setUint32(0, replaceFlags, Endian.little);
    } else {
      data.setUint8(0, replaceFlags);
    }
    data.setUint32(win32RenameLengthOffset, name.length * 2, Endian.little);
    for (var i = 0; i < name.length; i++) {
      data.setUint16(win32RenameNameOffset + i * 2, name[i], Endian.little);
    }
    final status = _ntSetInformationFile(
      handle,
      block,
      info.cast(),
      bytes,
      infoClass,
    );
    if (status < 0) throw ntFailure(operation, path, status);
  } finally {
    calloc.free(info);
  }
}

/// The NT path of [path] as the native calls take it: the full path that
/// `GetFullPathNameW` gives, unless the path is in the `\\?\` form already.
String _ntPathFor(String path, NtOperation operation) {
  final native = winApiPath(path);
  final full = native.startsWith(r'\\?\')
      ? native
      : _fullPathOf(native, operation);
  return ntPathOf(full);
}

/// The full path of [path] by `GetFullPathNameW`, which normalizes it the way
/// Windows does for any path it is given (plan 1.6, line 132). Its buffer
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
int _openNative(NtOperation operation, String path, int access, int options) {
  final ntPath = _ntPathFor(path, operation);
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
    final status = _ntCreateFile(
      handle,
      access,
      attributes,
      block,
      nullptr,
      win32AttributeNormal,
      win32ShareAll,
      win32FileOpen,
      options,
      nullptr,
      0,
    );
    if (status < 0) throw ntFailure(operation, path, status);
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
void _closeNative(int handle) => _ntClose(handle);

/// The bytes of the file at [path], read through a handle that shares delete
/// access, so a rename over the file or a delete of it goes through while the
/// stream is open; the stream goes on reading the file it opened. One chunk is
/// requested at a time, and the helper remains acquired until the stream
/// closes. The open is tried again while another program holds the file,
/// and a refusal that lasts is thrown.
Stream<List<int>> _readSharingDelete(
  String path,
  io.HelperIsolate helperIsolate,
) async* {
  helperIsolate.acquire();
  int? id;
  try {
    id = await _openStream(helperIsolate, path);
    while (true) {
      final chunk = await helperIsolate.run(_chunkRead(id, path));
      if (chunk == null) return;
      yield chunk;
    }
  } finally {
    if (id != null) await helperIsolate.run(_closeRead(id));
    await helperIsolate.release();
  }
}

/// Opens the handle of a stream of [path] on the helper, and answers its id:
/// tried again while another program holds the file.
Future<int> _openStream(io.HelperIsolate helperIsolate, String path) =>
    retryWhileShared(
      () => helperIsolate.run(_openRead(path)),
      codes: win32OpenRefusals,
    );

// The closures below are the ones given to the helper. Each is made by a
// function that holds only plain values, so the closure's context holds
// nothing but those values, never the helper or the port: the helper is not
// sendable, and a closure that carries it fails when it is sent.

/// The call that opens [path] for a stream.
int Function() _openRead(String path) =>
    () => _openReadHandleNative(path);

/// The call that reads the next chunk of the stream [id].
Uint8List? Function() _chunkRead(int id, String path) =>
    () => _readHandleChunkNative(id, path);

/// The call that closes the stream [id].
void Function() _closeRead(int id) =>
    () => _closeReadHandleNative(id);

/// The NT handles of the open streams, by the id each stream was given.
final _readHandles = <int, int>{};
int _nextReadHandle = 1;

/// Opens [path] for a stream and returns the stream's id.
int _openReadHandleNative(String path) {
  final handle = _openNative(
    NtOperation.open,
    path,
    win32GenericRead | win32Synchronize,
    win32ReadOptions,
  );
  final id = _nextReadHandle++;
  _readHandles[id] = handle;
  return id;
}

/// The next chunk of the stream [id], or null at the end of the file. The read
/// has no offset: the handle's own position moves with each read.
Uint8List? _readHandleChunkNative(int id, String path) {
  final handle = _readHandles[id];
  if (handle == null) {
    throw StateError('native read handle $id is not open');
  }
  final block = calloc<IoStatusBlock>();
  final buffer = calloc<Uint8>(_readChunk);
  try {
    final status = _ntReadFile(
      handle,
      0,
      nullptr,
      nullptr,
      block,
      buffer,
      _readChunk,
      nullptr,
      nullptr,
    );
    if (unsignedNtStatus(status) == ntStatusEndOfFile) return null;
    if (status < 0) throw ntFailure(NtOperation.read, path, status);
    final count = block.ref.information;
    if (count == 0) return null;
    return Uint8List.fromList(buffer.asTypedList(count));
  } finally {
    calloc
      ..free(block)
      ..free(buffer);
  }
}

/// Closes the stream [id]'s handle.
void _closeReadHandleNative(int id) {
  final handle = _readHandles.remove(id);
  if (handle != null) _closeNative(handle);
}

final DynamicLibrary _ntdll = DynamicLibrary.open('ntdll.dll');

/// The NT calls and their signatures, plan 1.1 (phnt `ntioapi.h`, `ntrtl.h`).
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
typedef _NtCreateFileDart = int Function(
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

final _NtCreateFileDart _ntCreateFile = _ntdll
    .lookupFunction<_NtCreateFileNative, _NtCreateFileDart>('NtCreateFile');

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
typedef _NtReadFileDart = int Function(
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

final _NtReadFileDart _ntReadFile = _ntdll
    .lookupFunction<_NtReadFileNative, _NtReadFileDart>('NtReadFile');

typedef _NtInformationNative = Int32 Function(
  IntPtr,
  Pointer<IoStatusBlock>,
  Pointer<Void>,
  Uint32,
  Int32,
);
typedef _NtInformationDart = int Function(
  int,
  Pointer<IoStatusBlock>,
  Pointer<Void>,
  int,
  int,
);

final _NtInformationDart _ntQueryInformationFile = _ntdll
    .lookupFunction<_NtInformationNative, _NtInformationDart>(
      'NtQueryInformationFile',
    );

final _NtInformationDart _ntSetInformationFile = _ntdll
    .lookupFunction<_NtInformationNative, _NtInformationDart>(
      'NtSetInformationFile',
    );

final int Function(int) _ntClose = _ntdll
    .lookupFunction<Int32 Function(IntPtr), int Function(int)>('NtClose');

final int Function(int, int, Pointer<Void>, int, Pointer<Void>)
_ntFlushBuffersFileEx = _ntdll
    .lookupFunction<
      Int32 Function(IntPtr, Uint32, Pointer<Void>, Uint32, Pointer<Void>),
      int Function(int, int, Pointer<Void>, int, Pointer<Void>)
    >('NtFlushBuffersFileEx');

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
