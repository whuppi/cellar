/// Windows quirk: files can't be deleted (or replaced by a rename) while a
/// handle is open — `ERROR_SHARING_VIOLATION`, where POSIX would
/// succeed. Deletes rename to a tombstone first, then reap; leftovers are
/// swept later. The rename to a tombstone is allowed only while every open
/// handle shares delete access, and a handle `dart:io` opens does not: a
/// file that a `dart:io` handle holds refuses the tombstone too, so each
/// delete and rename is tried again for a bounded time ([retryWhileShared])
/// when a handle from another program does not share delete access, and a
/// handle held longer than that fails the change.
///
/// A rename over a file always replaces it in one step, so its name is never
/// absent: a rename with POSIX semantics
/// ([_replaceWithPosixSemantics]) first, and the SDK's rename only when the
/// volume refuses that operation.
///
/// Flushing: a file's data is written from the cache by
/// `NtFlushBuffersFileEx(..., FLUSH_FLAGS_NO_SYNC)`, and the device cache is
/// flushed once per call by `FlushFileBuffers` on the last file the call
/// names. Both durability levels make that one device flush. A folder flush
/// is a no-op: the SDK renames with `MOVEFILE_WRITE_THROUGH`, so a rename has
/// reached the disk when it returns, and a delete is a rename to a tombstone
/// first.
library;

import 'dart:ffi';
import 'dart:io';
import 'dart:math' show max, min;
import 'dart:typed_data';

import 'package:cellar/src/backends/file_system/file_system_paths.dart'
    show baseForm;
import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/helper_isolate.dart';
import 'package:cellar/src/contract/durability.dart';
import 'package:cellar/src/foundation/clock.dart';
import 'package:cellar/src/foundation/random_hex.dart';
import 'package:cellar/src/rules/key_validation.dart' as keys;
import 'package:ffi/ffi.dart';

/// `ERROR_SHARING_VIOLATION`, "The process cannot access the file because
/// it is being used by another process." (Win32 system error code 32, 0x20,
/// in `winerror.h`).
const int windowsSharingViolation = 32;

/// `ERROR_ACCESS_DENIED`, "Access is denied." (Win32 system error code 5,
/// 0x5, in `winerror.h`): what a rename over a file answers while another
/// handle has that file open, and also what a permission failure answers.
const int windowsAccessDenied = 5;

/// Runs [open], and runs it again while it fails with one of [codes], a
/// sharing violation unless given.
///
/// Windows refuses to open a file for the instant a handle from another
/// program has it without sharing, for example a virus scanner. The refusal
/// says nothing about the file, so the open is tried again after a pause that
/// grows from one millisecond to twenty. After [wait] the last refusal is
/// rethrown. Every other error is thrown at once.
Future<T> retryWhileShared<T>(
  Future<T> Function() open, {
  Duration wait = const Duration(seconds: 1),
  Set<int> codes = const {windowsSharingViolation},
}) async {
  const longest = Duration(milliseconds: 20);
  final started = systemClock.monotonic();
  var pause = const Duration(milliseconds: 1);
  while (true) {
    try {
      return await open();
    } on FileSystemException catch (error, stack) {
      if (!codes.contains(error.osError?.errorCode) ||
          systemClock.monotonic() - started >= wait) {
        Error.throwWithStackTrace(error, stack);
      }
    }
    await Future<void>.delayed(pause);
    pause = pause * 2 > longest ? longest : pause * 2;
  }
}

/// The two flush calls [WindowsFileSystemOs.flush] makes for one file:
/// `NtFlushBuffersFileEx` with `FLUSH_FLAGS_NO_SYNC`, which writes the file's
/// cache without synchronizing the device's cache, and `FlushFileBuffers`,
/// which flushes the device.
abstract interface class WindowsFlushCalls {
  /// Writes the cache of the file at [path] without synchronizing the device.
  Future<void> flushNoSync(String path);

  /// Flushes the device for the file at [path].
  Future<void> flushSync(String path);
}

/// The longest path given to the Windows API as it is. `MAX_PATH` is 260 with
/// the closing zero, and a folder's path must leave room for a name of 12.
const int _longestPlainPath = 247;

/// The path the Windows API takes for [path]. A short path is given as it is. A
/// longer absolute one gets the `\\?\` form, which lifts the 260-character
/// limit: `C:\…` becomes `\\?\C:\…`, and `\\server\share` becomes
/// `\\?\UNC\server\share`. Windows resolves nothing in that form, so `.`, `..`
/// and doubled separators are resolved here first. A path that has the form
/// already, or a relative one, is kept.
String winApiPath(String path) {
  final native = path.replaceAll('/', r'\');
  if (native.length <= _longestPlainPath) return path;
  return _longForm(native);
}

/// The long form of an absolute [native] path: `\\?\C:\…`, or
/// `\\?\UNC\server\share\…`. Windows resolves nothing under the prefix, so `.`,
/// `..` and empty names are resolved here, never climbing over the drive or the
/// share. A path that has the form already, or is relative, is kept.
String _longForm(String native) {
  if (native.startsWith(r'\\?\') || native.startsWith(r'\\.\')) return native;
  if (native.startsWith(r'\\')) {
    return r'\\?\UNC\' + _resolved(native.substring(2), keep: 2);
  }
  final absolute = RegExp(r'^[a-zA-Z]:\\').hasMatch(native);
  if (!absolute) return native;
  final drive = _resolved(native, keep: 1);
  // A drive alone is still a root: `C:` is `C:\`.
  return r'\\?\' + (drive.length == 2 ? '$drive\\' : drive);
}

/// The path a listing of [path] is asked with, always in the `\\?\` form, however
/// short the folder: `C:/x` becomes `\\?\C:\x`, and `//s/x` becomes
/// `\\?\UNC\s\x`. A listing without the form misses every entry whose full path
/// is over 260 characters. A path of another system, which a test of this port
/// on that system lists, has no such form and stays as it is.
String listingPath(String path) {
  final long = _longForm(path.replaceAll('/', r'\'));
  return long.startsWith(r'\\') ? long : path;
}

/// The entry [listed], which a listing of [asked] gave in the form
/// [listingPath] makes, in cellar's form. Throws a [StateError] when [listed] is
/// not below [asked]: the system answered for another folder.
String listedForm(String listed, String asked) {
  final prefix = listingPath(asked).replaceAll('/', r'\');
  final stem = prefix.endsWith(r'\') ? prefix : '$prefix\\';
  final native = listed.replaceAll('/', r'\');
  if (!native.startsWith(stem)) {
    throw StateError('a listing of $asked gives $listed, not below it');
  }
  final below = native.substring(stem.length).replaceAll(r'\', '/');
  return asked.endsWith('/') ? '$asked$below' : '$asked/$below';
}

/// [path] with `.`, `..` and empty names resolved; the first [keep] names, the
/// drive or the server and its share, are never climbed over.
String _resolved(String path, {required int keep}) {
  final names = <String>[];
  for (final name in path.split(r'\')) {
    if (name.isEmpty || name == '.') continue;
    if (name == '..') {
      if (names.length > keep) names.removeLast();
      continue;
    }
    names.add(name);
  }
  return names.join(r'\');
}

/// See library doc — the delete/rename overrides.
class WindowsFileSystemOs extends DefaultFileSystemOs {
  /// Creates the Windows port; [flushCalls] replaces the ntdll calls in a
  /// test.
  WindowsFileSystemOs({WindowsFlushCalls? flushCalls, NativeIo? nativeIoPort})
    : _nativeIo = nativeIoPort ?? nativeIo,
      _flushCalls = flushCalls ?? _defaultFlushCalls(nativeIoPort ?? nativeIo);

  final WindowsFlushCalls _flushCalls;
  final NativeIo _nativeIo;

  /// Marker injected into a tombstoned file's name, followed by a
  /// microsecond timestamp so leftovers never collide with each other.
  /// A write refuses a key with a segment that contains it, so tombstones
  /// can't collide with objects written by this version.
  static const String tombstoneSuffix = keys.tombstoneSuffix;

  /// `ERROR_DISK_FULL`, "There is not enough space on the disk." (Win32
  /// system error code 112, 0x70, in `winerror.h`).
  static const int diskFull = 112;

  /// `ERROR_HANDLE_DISK_FULL`, "The disk is full." (Win32 system error code
  /// 39, 0x27, in `winerror.h`).
  static const int handleDiskFull = 39;

  @override
  String systemPath(String path) => windowsSeparators(path);

  @override
  Uri fileUri(String path) => Uri.file(systemPath(path), windows: true);

  @override
  bool get dropsTrailingDots => true;

  @override
  String baseOf(String given) =>
      baseForm(given, windows: true, cwd: Directory.current.path);

  @override
  bool isStoreFull(FileSystemException error) {
    final code = error.osError?.errorCode;
    return code == diskFull || code == handleDiskFull;
  }

  /// `ERROR_WRITE_PROTECT`, "The media is write protected." (Win32 system error
  /// code 19, 0x13, in `winerror.h`), what a read-only volume answers.
  static const int writeProtect = 19;

  @override
  bool isReadOnlyVolume(FileSystemException error) =>
      error.osError?.errorCode == writeProtect;

  /// Folders are never flushed on Windows (see [flush]), so no flush of one
  /// is refused for a reason of its own.
  @override
  bool isFlushRefusal(FileSystemException error) => false;

  /// `ERROR_NOT_SAME_DEVICE`, "The system cannot move the file to a different
  /// disk drive." (Win32 system error code 17, 0x11, in `winerror.h`).
  static const int notSameDevice = 17;

  /// A folder rename that an open file blocks answers a sharing violation or
  /// access denied. Access denied is also what a permission failure answers,
  /// and the two cannot be told apart from the error: both leave the folder
  /// where it was, which is what `VolumeInUseError` promises.
  @override
  bool isFolderInUse(FileSystemException error) {
    final code = error.osError?.errorCode;
    return code == windowsSharingViolation || code == windowsAccessDenied;
  }

  @override
  bool isCrossDevice(FileSystemException error) =>
      error.osError?.errorCode == notSameDevice;

  /// `ERROR_FILENAME_EXCED_RANGE`, "The filename or extension is too long",
  /// 206 (winerror.h).
  static const int filenameExceedsRange = 206;

  /// `ERROR_BUFFER_OVERFLOW`, "The file name is too long", 111 (winerror.h),
  /// which a name over 255 characters answers.
  static const int bufferOverflow = 111;

  @override
  bool isPathTooLong(FileSystemException error) {
    final code = error.osError?.errorCode;
    return code == filenameExceedsRange || code == bufferOverflow;
  }

  /// `ERROR_LOCK_VIOLATION`, "The process cannot access the file because
  /// another process has locked a portion of the file." (Win32 system error
  /// code 33, 0x21, in `winerror.h`).
  static const int lockViolation = 33;

  /// A lock on Windows is mandatory: it refuses a read or a write of the
  /// locked bytes through any other handle. The lock is taken on one byte far
  /// beyond the content of a lock file, so the file stays readable and
  /// writable.
  static const int _lockedByte = 1 << 40;

  @override
  Future<StoreLock> lockFile(
    String path, {
    Duration wait = storeLockWait,
    bool shared = false,
  }) async {
    var created = false;
    Future<StoreLock?> tryOpenAndLock() async {
      final RandomAccessFile handle;
      try {
        handle = await File(path).open(mode: FileMode.append);
      } on FileSystemException catch (error, stack) {
        if (created) Error.throwWithStackTrace(error, stack);
        created = true;
        await createLockFile(path);
        return tryOpenAndLock();
      }
      try {
        await handle.lock(
          shared ? FileLock.shared : FileLock.exclusive,
          _lockedByte,
          _lockedByte + 1,
        );
      } on FileSystemException catch (error, stack) {
        await handle.close();
        if (error.osError?.errorCode == lockViolation) return null;
        Error.throwWithStackTrace(error, stack);
      }
      return _WindowsLock(handle);
    }

    return retryLock(path, wait, tryOpenAndLock);
  }

  /// The answers of Windows to "is it there?" for a path that can name nothing:
  /// `ERROR_INVALID_NAME` (123), `ERROR_BAD_PATHNAME` (161), and
  /// `ERROR_DIRECTORY` (267), which a path below a FILE gets. Every other system
  /// answers no, so this one does too (winerror.h).
  static const Set<int> _namesNothing = {123, 161, 267};

  Future<bool> _isThere(Future<bool> Function() ask) async {
    try {
      return await ask();
    } on FileSystemException catch (error, stack) {
      if (_namesNothing.contains(error.osError?.errorCode)) return false;
      Error.throwWithStackTrace(error, stack);
    }
  }

  @override
  Future<bool> fileExists(String path) =>
      _isThere(() => super.fileExists(path));

  @override
  Future<bool> folderExists(String path) =>
      _isThere(() => super.folderExists(path));

  /// Windows names a folder whose listing failed with a `\*` at its end: the
  /// folder itself is what the question of "gone" is asked of.
  @override
  String folderOfListingError(String errorPath) {
    final folder = errorPath.endsWith(r'\*')
        ? errorPath.substring(0, errorPath.length - 2)
        : errorPath;
    return baseForm(folder, windows: true, cwd: Directory.current.path);
  }

  /// A listing is always asked in the `\\?\` form (see [listingPath]), and each
  /// entry comes back in cellar's form (see [listedForm]).
  @override
  Stream<FolderEntry> listFolder(String path, {required bool recursive}) =>
      super
          .listFolder(listingPath(path), recursive: recursive)
          .map(
            (entry) => FolderEntry(
              path: listedForm(entry.path, path),
              isFile: entry.isFile,
            ),
          );

  /// The name a delete renames [filePath] to before it removes it: in the same
  /// folder, the tombstone marker and a random stamp, so no clock can repeat a
  /// name. The file's own name is left out, so a long name still fits.
  String tombstonePath(String filePath) {
    final stamp = randomHex16();
    final folder = filePath.substring(0, filePath.lastIndexOf('/') + 1);
    return '$folder$tombstoneSuffix$stamp';
  }

  // Every cellar read opens through [_readSharingDelete], so a cellar writer
  // can replace the name while the read is in progress. A handle from another
  // program that does not share delete access still uses [retryWhileShared].

  @override
  Future<Uint8List> readFile(String path) =>
      retryWhileShared(() => _readBytes(path));

  @override
  Future<Uint8List> readFilePrefix(String path, {required int max}) =>
      retryWhileShared(() => _readBytes(path, length: max));

  @override
  Stream<List<int>> openRead(String path) =>
      _readSharingDelete(path, _nativeIo);

  @override
  Future<Uint8List> readFileRange(
    String path, {
    required int start,
    required int length,
  }) => retryWhileShared(() => _readBytes(path, start: start, length: length));

  Future<Uint8List> _readBytes(String path, {int start = 0, int? length}) {
    if (!Platform.isWindows) {
      if (length == null && start == 0) return _defaultReadFile(path);
      return _defaultReadFileRange(path, start: start, length: length);
    }
    return _nativeIo.run(
      () => _readSharingDeleteBytesNative(path, start: start, length: length),
    );
  }

  // A delete and a rename over a file are refused while another handle has
  // the file without delete sharing, which is every handle `dart:io` opens:
  // a read of another process, a virus scanner. Each is tried again for as
  // long as [retryWhileShared] waits.

  @override
  Future<void> deleteFile(String path) =>
      retryWhileShared(() => _deleteFileOnce(path));

  Future<void> _deleteFileOnce(String path) async {
    final file = File(path);
    if (!await file.exists()) return;
    // Rename to tombstone (allowed even with open handles), then try to
    // delete. If the delete fails (handle held), leave the tombstone
    // for the next sweep.
    final tombstone = File(tombstonePath(path));
    try {
      await file.rename(tombstone.path);
    } on FileSystemException {
      // Even the rename failed: fall back to a direct delete, which may throw.
      try {
        await file.delete();
      } on FileSystemException catch (error, stack) {
        if (await isGoneNow(this, path)) return;
        Error.throwWithStackTrace(error, stack);
      }
      return;
    }
    try {
      await tombstone.delete();
    } on FileSystemException {
      // Held — the next sweep will retry.
    }
  }

  @override
  Future<void> renameOver(String fromPath, String toPath) => retryWhileShared(
    () => _renameOverOnce(fromPath, toPath),
    codes: const {windowsSharingViolation, windowsAccessDenied},
  );

  Future<void> _renameOverOnce(String fromPath, String toPath) async {
    // POSIX semantics replace the destination in one step, so its name is
    // never absent. The SDK path is only for volumes that refuse the POSIX
    // flag.
    if (await _nativeIo.run(
      () => _replaceWithPosixSemantics(fromPath, toPath),
    )) {
      return;
    }
    try {
      await File(fromPath).rename(toPath);
    } on FileSystemException catch (error, stack) {
      final code = error.osError?.errorCode;
      if (code != windowsAccessDenied && code != windowsSharingViolation) {
        Error.throwWithStackTrace(error, stack);
      }
      Error.throwWithStackTrace(error, stack);
    }
  }

  /// The system's error code is not read: by the time a second call could
  /// ask for it the runtime may have replaced it. Whether the source is
  /// there tells the one failure a caller treats differently.
  @override
  Future<void> hardLink(String existingPath, String linkPath) async {
    final made = await _nativeIo.run(
      () => _createHardLinkNative(existingPath, linkPath),
    );
    if (made) return;
    if (!await File(existingPath).exists()) {
      throw PathNotFoundException(
        existingPath,
        const OSError('CreateHardLinkW failed'),
        'link failed',
      );
    }
    throw FileSystemException(
      'link failed',
      linkPath,
      const OSError('CreateHardLinkW failed'),
    );
  }

  @override
  Future<void> flush({
    required List<String> files,
    required List<String> folders,
    required Durability level,
  }) async {
    // Every file but the last writes its cache without a device sync; the
    // last file's FlushFileBuffers flushes the device once for the whole call.
    for (var i = 0; i < files.length; i++) {
      final path = files[i];
      if (i == files.length - 1) {
        await _flushCalls.flushSync(path);
      } else {
        await _flushCalls.flushNoSync(path);
      }
    }
  }
}

WindowsFlushCalls _defaultFlushCalls(NativeIo nativeIo) =>
    Platform.isWindows ? _NtFlushCalls(nativeIo) : const _DartIoFlushCalls();

final class _DartIoFlushCalls implements WindowsFlushCalls {
  const _DartIoFlushCalls();

  @override
  Future<void> flushNoSync(String path) => _flushWithIo(path);

  @override
  Future<void> flushSync(String path) => _flushWithIo(path);
}

/// The old `dart:io` flush, for a host that cannot call `ntdll.dll` (tests
/// that run `WindowsFileSystemOs` on another system).
Future<void> _flushWithIo(String path) async {
  // Opening for append creates a missing file; a flush must not.
  if (!await File(path).exists()) {
    throw FileSystemException('flush failed: no such file', path);
  }
  final handle = await File(path).open(mode: FileMode.append);
  try {
    await handle.flush();
  } finally {
    await handle.close();
  }
}

final class _NtFlushCalls implements WindowsFlushCalls {
  const _NtFlushCalls(this._nativeIo);

  final NativeIo _nativeIo;

  @override
  Future<void> flushNoSync(String path) async {
    if (!await File(path).exists()) {
      throw FileSystemException('flush failed: no such file', path);
    }
    await _nativeIo.run(() => _flushNoSyncNative(path));
  }

  @override
  Future<void> flushSync(String path) async {
    if (!await File(path).exists()) {
      throw FileSystemException('flush failed: no such file', path);
    }
    await _nativeIo.run(() => _flushSyncNative(path));
  }
}

void _flushNoSyncNative(String path) {
  final handle = _openFlushHandleNative(path);
  final statusBlock = calloc<UintPtr>(2);
  try {
    final status = _ntFlushBuffersFileEx(
      handle,
      _flushFlagsNoSync,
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
    _genericWrite,
    _shareRead | _shareWrite | _shareDelete,
    nullptr,
    _openExisting,
    _attributeNormal,
    0,
  );
  calloc.free(name);
  if (handle == _invalidHandle) {
    throw FileSystemException('flush failed', path);
  }
  return handle;
}

/// `FLUSH_FLAGS_NO_SYNC` in Windows' `ntioapi.h`: file data and metadata are
/// written from the file cache, without synchronizing the storage's cache.
const int _flushFlagsNoSync = 0x00000002;

final DynamicLibrary _ntdll = DynamicLibrary.open('ntdll.dll');

final int Function(int, int, Pointer<Void>, int, Pointer<Void>)
_ntFlushBuffersFileEx = _ntdll
    .lookupFunction<
      Int32 Function(IntPtr, Uint32, Pointer<Void>, Uint32, Pointer<Void>),
      int Function(int, int, Pointer<Void>, int, Pointer<Void>)
    >('NtFlushBuffersFileEx');

final class _WindowsLock implements StoreLock {
  _WindowsLock(this._handle);

  final RandomAccessFile _handle;
  bool _released = false;

  @override
  Future<void> release() async {
    if (_released) return;
    _released = true;
    try {
      await _handle.unlock(
        WindowsFileSystemOs._lockedByte,
        WindowsFileSystemOs._lockedByte + 1,
      );
    } finally {
      await _handle.close();
    }
  }
}

// ── A streamed read that shares delete access ──

/// The bytes of the file at [path], read through a handle that shares delete
/// access, so a rename over the file or a delete of it goes through while
/// the stream is open; the stream goes on reading the file it opened.
///
/// A handle `dart:io` opens shares no delete access. When this open is
/// refused the read goes to `dart:io`, which reports why in its own types.
/// The handle stays in the helper isolate, and one chunk is requested at a
/// time. The helper remains acquired until the stream closes.
Stream<List<int>> _readSharingDelete(String path, NativeIo nativeIo) async* {
  if (!Platform.isWindows) {
    yield* File(path).openRead();
    return;
  }
  nativeIo.acquire();
  int? handle;
  try {
    handle = await nativeIo.run(() => _openReadHandleNative(path));
    if (handle == null) {
      yield* File(path).openRead();
      return;
    }
    while (true) {
      final chunk = await nativeIo.run(
        () => _readReadHandleNative(handle!, path),
      );
      if (chunk == null) return;
      yield chunk;
    }
  } finally {
    if (handle != null) {
      await nativeIo.run(() => _closeReadHandleNative(handle!));
    }
    await nativeIo.release();
  }
}

final _readHandles = <int, Pointer<Void>>{};
int _nextReadHandle = 1;

int? _openReadHandleNative(String path) {
  final name = winApiPath(path).toNativeUtf16();
  final handle = _createFile(
    name,
    _genericRead,
    _shareRead | _shareWrite | _shareDelete,
    nullptr,
    _openExisting,
    _attributeNormal | _sequentialScan,
    0,
  );
  calloc.free(name);
  if (handle == _invalidHandle) return null;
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
    _genericRead,
    _shareRead | _shareWrite | _shareDelete,
    nullptr,
    _openExisting,
    _attributeNormal | _sequentialScan,
    0,
  );
  calloc.free(name);
  if (handle == _invalidHandle) {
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
    if (_setFilePointerEx(handle, start, position, _fileBegin) == 0) {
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

/// The bytes one `ReadFile` call asks for, the size `dart:io` reads by.
const int _readChunk = 65536;
const int _fileBegin = 0;

// ── A rename with POSIX semantics ──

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
  if (!Platform.isWindows) return false;
  final from = winApiPath(fromPath).toNativeUtf16();
  final handle = _createFile(
    from,
    _deleteAccess | _synchronize | _genericWrite,
    _shareRead | _shareWrite | _shareDelete,
    nullptr,
    _openExisting,
    _attributeNormal,
    0,
  );
  calloc.free(from);
  if (handle == _invalidHandle) return false;
  // FILE_RENAME_INFO: the flags (4 bytes, then 4 of padding), the root
  // folder's handle (8 bytes, zero for a full path), the length of the name
  // in bytes (4 bytes), and the name in UTF-16.
  final name = winApiPath(toPath).codeUnits;
  final size = _renameNameOffset + name.length * 2 + 2;
  final info = calloc<Uint8>(size);
  try {
    final data = ByteData.sublistView(info.asTypedList(size))
      ..setUint32(
        0,
        _renameReplaceIfExists | _renamePosixSemantics,
        Endian.little,
      )
      ..setUint32(_renameLengthOffset, name.length * 2, Endian.little);
    for (var i = 0; i < name.length; i++) {
      data.setUint16(_renameNameOffset + i * 2, name[i], Endian.little);
    }
    if (_setFileInformationByHandle(
          handle,
          _fileRenameInfoEx,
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

// Values from `winnt.h`, `fileapi.h` and `winbase.h`.
const int _deleteAccess = 0x00010000;
const int _synchronize = 0x00100000;
const int _genericWrite = 0x40000000;
const int _genericRead = 0x80000000;
const int _shareRead = 0x1;
const int _shareWrite = 0x2;
const int _shareDelete = 0x4;
const int _openExisting = 3;
const int _attributeNormal = 0x80;
const int _sequentialScan = 0x08000000;
const int _invalidHandle = -1;

/// `FileRenameInfoEx` in `FILE_INFO_BY_HANDLE_CLASS`.
const int _fileRenameInfoEx = 22;
const int _renameReplaceIfExists = 0x1;
const int _renamePosixSemantics = 0x2;
const int _renameLengthOffset = 16;
const int _renameNameOffset = 20;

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
