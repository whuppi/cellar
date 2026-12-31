import 'dart:io' show FileSystemException;
import 'dart:typed_data';

import 'package:cellar/src/backends/file_system/os/file_system_os.dart'
    show StoreLock;

/// A rename that moved the file and whose flush then failed. The names are
/// changed, so the rename is not to be made again: a caller gives the failure up
/// as it is, whatever its code.
final class RenameNotFlushed extends FileSystemException {
  /// The flush after the rename failed as [failure] says.
  RenameNotFlushed(FileSystemException failure)
    : super(
        'the rename was made and its flush failed: ${failure.message}',
        failure.path,
        failure.osError,
      );
}

/// The Windows calls a port makes beyond `dart:io`: the two flushes of a file,
/// a read through a handle that shares delete access, the rename and the delete
/// with POSIX semantics, the hard link and the lock. `Win32FfiCalls` makes them through `dart:ffi`;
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

  /// Renames [fromPath] over [toPath] with POSIX semantics. A refusal throws a
  /// `FileSystemException` with the system's code; it leaves both files as
  /// they were. A flush of the renamed file follows, and one that fails throws
  /// [RenameNotFlushed].
  Future<void> replaceWithPosixSemantics(String fromPath, String toPath);

  /// Deletes the file at [path] in place, with POSIX semantics, through a handle
  /// opened for write-through: the name is gone when the call returns, also
  /// while another handle that shares delete access is open, and its removal is
  /// a change of a written-through request. A refusal throws a
  /// `FileSystemException` with the system's code and leaves the file.
  Future<void> deleteWithPosixSemantics(String path);

  /// Makes [linkPath] a second name of [existingPath]. A source that is not
  /// there throws a `PathNotFoundException`; any other refusal throws a
  /// `FileSystemException` with the system's code.
  Future<void> createHardLink(String existingPath, String linkPath);

  /// Asks once, without waiting, for the lock on the byte [byte] of the file at
  /// [path]: shared when [shared], else exclusive. Answers null when another
  /// holds it in the way. Throws a `LockOpenFailed` when the file cannot be
  /// opened, one that is not there included: the port makes the file and asks
  /// again. This call runs on the caller's isolate, and to make a file takes
  /// the system some milliseconds now and then. It throws a
  /// `FileSystemException` for any other failure, each with the type and the
  /// code that `dart:io` gives it.
  ///
  /// It is here and not in the port because `dart:io` gives such a lock up
  /// only when its memory is collected: the lock of an isolate that was killed
  /// stays held for as long as its process has nothing to do. The real call
  /// closes it with its isolate. A host without that call has `dart:io`'s.
  Future<StoreLock?> tryLock(
    String path, {
    required int byte,
    required bool shared,
  });
}
