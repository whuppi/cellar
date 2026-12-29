// vm-only: the Windows calls through dart:io, for a host that cannot load kernel32.dll.
import 'dart:io';
import 'dart:math' show max;
import 'dart:typed_data';

import 'package:cellar/src/backends/file_system/os/file_system_os.dart'
    show StoreLock;
import 'package:cellar/src/backends/file_system/os/platform/windows/win32_calls.dart';
import 'package:cellar/src/backends/file_system/os/platform/windows/win32_numbers.dart';
import 'package:cellar/src/backends/file_system/os/store_lock.dart';

/// The Windows calls through `dart:io` alone, for a host that cannot load
/// `kernel32.dll`: what the port did on every system before its calls were
/// passed in. A test builds a Windows port with these on such a host.
class DartIoWin32Calls implements Win32Calls {
  /// The `dart:io` calls.
  const DartIoWin32Calls();

  @override
  Future<void> flushNoSync(String path) => _flushWithIo(path);

  @override
  Future<void> flushSync(String path) => _flushWithIo(path);

  @override
  Future<Uint8List> readBytes(String path, {int start = 0, int? length}) {
    if (length == null && start == 0) return _defaultReadFile(path);
    return _defaultReadFileRange(path, start: start, length: length);
  }

  @override
  Stream<List<int>> openRead(String path) => File(path).openRead();

  @override
  Future<void> replaceWithPosixSemantics(
    String fromPath,
    String toPath,
  ) async => throw FileSystemException(
    'rename failed',
    fromPath,
    const OSError('not on this host', 50),
  );

  @override
  Future<void> deleteWithPosixSemantics(String path) async =>
      throw FileSystemException(
        'delete failed',
        path,
        const OSError('not on this host', 50),
      );

  @override
  Future<void> createHardLink(String existingPath, String linkPath) async =>
      throw FileSystemException(
        'link failed',
        linkPath,
        const OSError('not on this host', 50),
      );

  @override
  Future<StoreLock?> tryLock(
    String path, {
    required int byte,
    required bool shared,
  }) async {
    final RandomAccessFile handle;
    // The open to append would make the file, and the real call makes none.
    if (!await File(path).exists()) {
      final folder = await File(path).parent.exists();
      final error = OSError('not there', folder ? 2 : 3);
      throw LockOpenFailed(
        PathNotFoundException(path, error, 'Cannot open file'),
      );
    }
    try {
      handle = await File(path).open(mode: FileMode.append);
    } on FileSystemException catch (error, stack) {
      Error.throwWithStackTrace(LockOpenFailed(error), stack);
    }
    try {
      await handle.lock(
        shared ? FileLock.shared : FileLock.exclusive,
        byte,
        byte + 1,
      );
    } on FileSystemException catch (error, stack) {
      await handle.close();
      if (error.osError?.errorCode == lockViolation) return null;
      Error.throwWithStackTrace(error, stack);
    }
    return _IoLock(handle, byte);
  }
}

final class _IoLock implements StoreLock {
  _IoLock(this._handle, this._byte);

  final RandomAccessFile _handle;
  final int _byte;
  bool _released = false;

  @override
  Future<void> release() async {
    if (_released) return;
    _released = true;
    try {
      await _handle.unlock(_byte, _byte + 1);
    } finally {
      await _handle.close();
    }
  }
}

/// The old `dart:io` flush, for a host that cannot call `ntdll.dll` (tests
/// that run `WindowsFileSystemOs` on another system).
Future<void> _flushWithIo(String path) async {
  // Opening for append creates a missing file; a flush must not.
  if (!await File(path).exists()) {
    throw FileSystemException(
      'flush failed: no such file',
      path,
      const OSError('no such file', 2),
    );
  }
  final handle = await File(path).open(mode: FileMode.append);
  try {
    await handle.flush();
  } finally {
    await handle.close();
  }
}

Future<Uint8List> _defaultReadFile(String path) => File(path).readAsBytes();

Future<Uint8List> _defaultReadFileRange(
  String path, {
  required int start,
  required int? length,
}) async {
  final raf = await File(path).open(mode: FileMode.read);
  try {
    await raf.setPosition(start);
    final count = length ?? max(0, await raf.length() - start);
    return await raf.read(count);
  } finally {
    await raf.close();
  }
}
