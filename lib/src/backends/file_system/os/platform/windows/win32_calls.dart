import 'dart:typed_data';

/// The Windows calls a port makes beyond `dart:io`: the two flushes of a file,
/// a read through a handle that shares delete access, the rename with POSIX
/// semantics and the hard link. `Win32FfiCalls` makes them through `dart:ffi`;
/// a test may pass its own.
abstract interface class Win32Calls {
  /// Writes the cache of the file at [path] without synchronizing the device.
  Future<void> flushNoSync(String path);

  /// Flushes the device for the file at [path].
  Future<void> flushSync(String path);

  /// [length] bytes of the file at [path] from byte [start]; the whole file
  /// when [start] is 0 and [length] is null.
  Future<Uint8List> readBytes(String path, {int start = 0, int? length});

  /// The content of the file at [path] as a stream, read through a handle that
  /// shares delete access.
  Stream<List<int>> openRead(String path);

  /// Renames [fromPath] over [toPath] with POSIX semantics; false when Windows
  /// refused the rename, which leaves both files as they were.
  Future<bool> replaceWithPosixSemantics(String fromPath, String toPath);

  /// Makes [linkPath] a second name of [existingPath]; false when Windows
  /// refused the link.
  Future<bool> createHardLink(String existingPath, String linkPath);
}
