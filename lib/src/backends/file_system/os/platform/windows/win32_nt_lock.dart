/// The lock of the Windows port: one byte of a file, by `NtLockFile`, on a
/// handle that is closed with the isolate that holds it.
library;

import 'dart:ffi';
import 'dart:io';

import 'package:cellar/src/backends/file_system/os/file_system_os.dart'
    show StoreLock;
import 'package:cellar/src/backends/file_system/os/platform/windows/win32_nt_calls.dart';
import 'package:cellar/src/backends/file_system/os/platform/windows/win32_nt_status.dart';
import 'package:cellar/src/backends/file_system/os/platform/windows/win32_nt_structs.dart';
import 'package:cellar/src/backends/file_system/os/platform/windows/win32_numbers.dart';
import 'package:cellar/src/backends/file_system/os/store_lock.dart'
    show LockOpenFailed;
import 'package:ffi/ffi.dart';

/// See `Win32Calls.tryLock`. The file is opened as `dart:io` opens one to
/// append (`_wopen` with `O_RDWR | O_CREAT | O_BINARY | O_NOINHERIT` in the
/// SDK's `runtime/bin/file_win.cc`): read and write access, shared for both and
/// not for a delete, so a file whose lock is held cannot be deleted. The handle
/// is synchronous and no child process inherits it.
StoreLock? tryNtLock(String path, {required int byte, required bool shared}) {
  final int handle;
  try {
    handle = openNtFile(
      NtOperation.open,
      path,
      win32GenericRead |
          win32GenericWrite |
          win32Synchronize |
          win32FileReadAttributes,
      win32FlushOptions,
      share: win32ShareRead | win32ShareWrite,
      disposition: win32FileOpenIf,
      systemCode: true,
    );
  } on FileSystemException catch (failure, stack) {
    Error.throwWithStackTrace(
      LockOpenFailed(asDartIoFailure('Cannot open file', failure)),
      stack,
    );
  }
  // The finalizer has the handle before the lock is asked for: an isolate can
  // be killed between any two calls, and none of them may leave a lock that
  // nothing closes.
  final lock = _NtLock(handle, path, byte);
  _lockHandles.attach(lock, Pointer.fromAddress(handle), detach: lock);
  try {
    if (ntLockGranted(path, _lockByte(handle, byte, shared: shared))) {
      return lock;
    }
  } on FileSystemException catch (failure, stack) {
    lock._close();
    Error.throwWithStackTrace(failure, stack);
  }
  lock._close();
  return null;
}

/// Asks for the lock on [byte] of [handle] without waiting, and answers the
/// status.
int _lockByte(int handle, int byte, {required bool shared}) {
  final block = calloc<IoStatusBlock>();
  final range = calloc<Int64>(2);
  try {
    range[0] = byte;
    range[1] = 1;
    return ntLockFile(
      handle,
      0,
      nullptr,
      nullptr,
      block,
      range,
      range + 1,
      0,
      1,
      shared ? 0 : 1,
    );
  } finally {
    calloc
      ..free(block)
      ..free(range);
  }
}

final class _NtLock implements StoreLock, Finalizable {
  _NtLock(this._handle, this._path, this._byte);

  final int _handle;
  final String _path;
  final int _byte;
  bool _released = false;

  @override
  Future<void> release() async {
    if (_released) return;
    _released = true;
    final block = calloc<IoStatusBlock>();
    final range = calloc<Int64>(2);
    try {
      range[0] = _byte;
      range[1] = 1;
      final status = ntUnlockFile(_handle, block, range, range + 1, 0);
      if (status < 0) {
        throw asDartIoFailure(
          'unlock failed',
          ntFailure(NtOperation.lock, _path, status, systemCode: true),
        );
      }
    } finally {
      calloc
        ..free(block)
        ..free(range);
      _close();
    }
  }

  void _close() {
    _lockHandles.detach(this);
    closeNtHandle(_handle);
  }
}

/// Closes the handle of each [_NtLock] that nobody can release any more. A
/// top-level variable, so it lives as long as its isolate.
final NativeFinalizer _lockHandles = NativeFinalizer(closeHandle);
