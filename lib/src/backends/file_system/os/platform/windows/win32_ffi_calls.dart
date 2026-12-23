/// The Windows calls beyond `dart:io`, through `dart:ffi`: `kernel32.dll` and
/// `ntdll.dll`. Nothing is looked up when a [Win32FfiCalls] is built: each
/// library and symbol is resolved on its first call.
library;

import 'dart:ffi';
import 'dart:io';
import 'dart:math' show max, min;
import 'dart:typed_data';

import 'package:cellar/src/backends/file_system/os/helper_isolate.dart' as io;
import 'package:cellar/src/backends/file_system/os/platform/windows/win32_calls.dart';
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
      throw FileSystemException('flush failed: no such file', path);
    }
    await _helperIsolate.run(() => _flushNoSyncNative(path));
  }

  @override
  Future<void> flushSync(String path) async {
    if (!await File(path).exists()) {
      throw FileSystemException('flush failed: no such file', path);
    }
    await _helperIsolate.run(() => _flushSyncNative(path));
  }

  @override
  Future<Uint8List> readBytes(String path, {int start = 0, int? length}) =>
      _helperIsolate.run(
        () => _readSharingDeleteBytesNative(path, start: start, length: length),
      );

  @override
  Stream<List<int>> openRead(String path) =>
      _readSharingDelete(path, _helperIsolate);

  @override
  Future<bool> replaceWithPosixSemantics(String fromPath, String toPath) =>
      _helperIsolate.run(() => _replaceWithPosixSemantics(fromPath, toPath));

  @override
  Future<bool> createHardLink(String existingPath, String linkPath) =>
      _helperIsolate.run(() => _createHardLinkNative(existingPath, linkPath));
}

void _flushNoSyncNative(String path) {
  final handle = _openFlushHandleNative(path);
  final statusBlock = calloc<UintPtr>(2);
  try {
    final status = _ntFlushBuffersFileEx(
      handle,
      win32FlushFlagsNoSync,
      nullptr,
      0,
      statusBlock.cast(),
    );
    if (status != 0) throw FileSystemException('flush failed', path);
  } finally {
    calloc.free(statusBlock);
    _closeHandle(handle);
  }
}

void _flushSyncNative(String path) {
  final handle = _openFlushHandleNative(path);
  try {
    if (_flushFileBuffers(handle) == 0) {
      throw FileSystemException('flush failed', path);
    }
  } finally {
    _closeHandle(handle);
  }
}

int _openFlushHandleNative(String path) {
  final name = winApiPath(path).toNativeUtf16();
  final handle = _createFile(
    name,
    win32GenericWrite,
    win32ShareRead | win32ShareWrite | win32ShareDelete,
    nullptr,
    win32OpenExisting,
    win32AttributeNormal,
    0,
  );
  calloc.free(name);
  if (handle == win32InvalidHandle) {
    throw FileSystemException('flush failed', path);
  }
  return handle;
}

final DynamicLibrary _ntdll = DynamicLibrary.open('ntdll.dll');
final int Function(int, int, Pointer<Void>, int, Pointer<Void>)
_ntFlushBuffersFileEx = _ntdll
    .lookupFunction<
      Int32 Function(IntPtr, Uint32, Pointer<Void>, Uint32, Pointer<Void>),
      int Function(int, int, Pointer<Void>, int, Pointer<Void>)
    >('NtFlushBuffersFileEx');

/// The bytes of the file at [path], read through a handle that shares delete
/// access, so a rename over the file or a delete of it goes through while
/// the stream is open; the stream goes on reading the file it opened.
///
/// A handle `dart:io` opens shares no delete access. When this open is
/// refused the read goes to `dart:io`, which reports why in its own types.
/// The handle stays in the helper isolate, and one chunk is requested at a
/// time. The helper remains acquired until the stream closes.
Stream<List<int>> _readSharingDelete(
  String path,
  io.HelperIsolate helperIsolate,
) async* {
  helperIsolate.acquire();
  int? handle;
  try {
    handle = await helperIsolate.run(() => _openReadHandleNative(path));
    if (handle == null) {
      yield* File(path).openRead();
      return;
    }
    while (true) {
      final chunk = await helperIsolate.run(
        () => _readReadHandleNative(handle!, path),
      );
      if (chunk == null) return;
      yield chunk;
    }
  } finally {
    if (handle != null) {
      await helperIsolate.run(() => _closeReadHandleNative(handle!));
    }
    await helperIsolate.release();
  }
}

final _readHandles = <int, Pointer<Void>>{};
int _nextReadHandle = 1;
int? _openReadHandleNative(String path) {
  final name = winApiPath(path).toNativeUtf16();
  final handle = _createFile(
    name,
    win32GenericRead,
    win32ShareRead | win32ShareWrite | win32ShareDelete,
    nullptr,
    win32OpenExisting,
    win32AttributeNormal | win32SequentialScan,
    0,
  );
  calloc.free(name);
  if (handle == win32InvalidHandle) return null;
  final id = _nextReadHandle++;
  _readHandles[id] = Pointer<Void>.fromAddress(handle);
  return id;
}

Uint8List? _readReadHandleNative(int id, String path) {
  final pointer = _readHandles[id];
  if (pointer == null) {
    throw StateError('native read handle $id is not open');
  }
  final buffer = calloc<Uint8>(_readChunk);
  final count = calloc<Uint32>();
  try {
    if (_readFile(pointer.address, buffer, _readChunk, count, nullptr) == 0) {
      throw FileSystemException('read failed', path);
    }
    if (count.value == 0) return null;
    return Uint8List.fromList(buffer.asTypedList(count.value));
  } finally {
    calloc
      ..free(buffer)
      ..free(count);
  }
}

void _closeReadHandleNative(int id) {
  final pointer = _readHandles.remove(id);
  if (pointer != null) _closeHandle(pointer.address);
}

Uint8List _readSharingDeleteBytesNative(
  String path, {
  int start = 0,
  int? length,
}) {
  final name = winApiPath(path).toNativeUtf16();
  final handle = _createFile(
    name,
    win32GenericRead,
    win32ShareRead | win32ShareWrite | win32ShareDelete,
    nullptr,
    win32OpenExisting,
    win32AttributeNormal | win32SequentialScan,
    0,
  );
  calloc.free(name);
  if (handle == win32InvalidHandle) {
    throw FileSystemException('open failed', path);
  }

  final buffer = calloc<Uint8>(_readChunk);
  final count = calloc<Uint32>();
  final size = calloc<Int64>();
  final position = calloc<Int64>();
  try {
    if (_getFileSizeEx(handle, size) == 0) {
      throw FileSystemException('could not get file size', path);
    }
    final available = max(0, size.value - start);
    final wanted = length == null ? available : min(length, available);
    if (_setFilePointerEx(handle, start, position, win32FileBegin) == 0) {
      throw FileSystemException('could not seek', path);
    }
    final bytes = Uint8List(wanted);
    var offset = 0;
    while (offset < wanted) {
      if (_readFile(handle, buffer, _readChunk, count, nullptr) == 0) {
        throw FileSystemException('read failed', path);
      }
      if (count.value == 0) break;
      final read = min(count.value, wanted - offset);
      bytes.setRange(offset, offset + read, buffer.asTypedList(read));
      offset += read;
    }
    return offset == wanted ? bytes : bytes.sublist(0, offset);
  } finally {
    calloc
      ..free(buffer)
      ..free(count)
      ..free(size)
      ..free(position);
    _closeHandle(handle);
  }
}

/// The bytes one `ReadFile` call asks for, the size `dart:io` reads by.
const int _readChunk = 65536;

/// Renames [fromPath] over [toPath] with `FILE_RENAME_FLAG_POSIX_SEMANTICS`,
/// and flushes the renamed file; false when Windows refused the rename, which
/// leaves both files as they were.
///
/// With that flag a rename replaces a destination that other handles hold
/// open, as long as each of them shares delete access: those handles keep
/// reading the file they opened, and the name answers with the new file at
/// once. NTFS takes the flag from Windows 10 version 1709; a filesystem
/// that does not take it refuses the call.
bool _replaceWithPosixSemantics(String fromPath, String toPath) {
  final from = winApiPath(fromPath).toNativeUtf16();
  final handle = _createFile(
    from,
    win32DeleteAccess | win32Synchronize | win32GenericWrite,
    win32ShareRead | win32ShareWrite | win32ShareDelete,
    nullptr,
    win32OpenExisting,
    win32AttributeNormal,
    0,
  );
  calloc.free(from);
  if (handle == win32InvalidHandle) return false;
  // FILE_RENAME_INFO: the flags (4 bytes, then 4 of padding), the root
  // folder's handle (8 bytes, zero for a full path), the length of the name
  // in bytes (4 bytes), and the name in UTF-16.
  final name = winApiPath(toPath).codeUnits;
  final size = win32RenameNameOffset + name.length * 2 + 2;
  final info = calloc<Uint8>(size);
  try {
    final data = ByteData.sublistView(info.asTypedList(size))
      ..setUint32(
        0,
        win32RenameReplaceIfExists | win32RenamePosixSemantics,
        Endian.little,
      )
      ..setUint32(win32RenameLengthOffset, name.length * 2, Endian.little);
    for (var i = 0; i < name.length; i++) {
      data.setUint16(win32RenameNameOffset + i * 2, name[i], Endian.little);
    }
    if (_setFileInformationByHandle(
          handle,
          win32FileRenameInfoEx,
          info.cast(),
          size,
        ) ==
        0) {
      return false;
    }
    _flushFileBuffers(handle);
    return true;
  } finally {
    calloc.free(info);
    _closeHandle(handle);
  }
}

final DynamicLibrary _kernel32 = DynamicLibrary.open('kernel32.dll');

final int Function(Pointer<Utf16>, int, int, Pointer<Void>, int, int, int)
_createFile = _kernel32
    .lookupFunction<
      IntPtr Function(
        Pointer<Utf16>,
        Uint32,
        Uint32,
        Pointer<Void>,
        Uint32,
        Uint32,
        IntPtr,
      ),
      int Function(Pointer<Utf16>, int, int, Pointer<Void>, int, int, int)
    >('CreateFileW');

final int Function(int, int, Pointer<Void>, int) _setFileInformationByHandle =
    _kernel32.lookupFunction<
      Int32 Function(IntPtr, Int32, Pointer<Void>, Uint32),
      int Function(int, int, Pointer<Void>, int)
    >('SetFileInformationByHandle');

final int Function(int, Pointer<Uint8>, int, Pointer<Uint32>, Pointer<Void>)
_readFile = _kernel32
    .lookupFunction<
      Int32 Function(
        IntPtr,
        Pointer<Uint8>,
        Uint32,
        Pointer<Uint32>,
        Pointer<Void>,
      ),
      int Function(int, Pointer<Uint8>, int, Pointer<Uint32>, Pointer<Void>)
    >('ReadFile');

final int Function(int, int, Pointer<Int64>, int) _setFilePointerEx = _kernel32
    .lookupFunction<
      Int32 Function(IntPtr, Int64, Pointer<Int64>, Uint32),
      int Function(int, int, Pointer<Int64>, int)
    >('SetFilePointerEx');

final int Function(int, Pointer<Int64>) _getFileSizeEx = _kernel32
    .lookupFunction<
      Int32 Function(IntPtr, Pointer<Int64>),
      int Function(int, Pointer<Int64>)
    >('GetFileSizeEx');

final int Function(Pointer<Utf16>, Pointer<Utf16>, Pointer<Void>)
_createHardLink = _kernel32
    .lookupFunction<
      Int32 Function(Pointer<Utf16>, Pointer<Utf16>, Pointer<Void>),
      int Function(Pointer<Utf16>, Pointer<Utf16>, Pointer<Void>)
    >('CreateHardLinkW');

bool _createHardLinkNative(String existingPath, String linkPath) {
  final existing = winApiPath(existingPath).toNativeUtf16();
  final link = winApiPath(linkPath).toNativeUtf16();
  final made = _createHardLink(link, existing, nullptr) != 0;
  calloc
    ..free(existing)
    ..free(link);
  return made;
}

final int Function(int) _flushFileBuffers = _kernel32
    .lookupFunction<Int32 Function(IntPtr), int Function(int)>(
      'FlushFileBuffers',
    );

final int Function(int) _closeHandle = _kernel32
    .lookupFunction<Int32 Function(IntPtr), int Function(int)>('CloseHandle');
