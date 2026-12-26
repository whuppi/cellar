// vm-only: the Windows calls through dart:io, for a host that cannot load kernel32.dll.
import 'dart:io';
import 'dart:math' show max;
import 'dart:typed_data';

import 'package:cellar/src/backends/file_system/os/platform/windows/win32_calls.dart';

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
