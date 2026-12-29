/// The behaviour every file system class shares: the file operations that
/// use `dart:io` alone. A system's class extends it and supplies the ones
/// that need its own calls (locks, links, the flush); there is no default
/// for those.
library;

import 'dart:async';
import 'dart:io';
import 'dart:math' show max, min;
import 'dart:typed_data';

import 'package:cellar/src/backends/file_system/file_system_paths.dart'
    show baseForm;
import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/lock_file.dart';
import 'package:cellar/src/backends/file_system/os/shared/dart_io/call_limit.dart';
import 'package:cellar/src/foundation/clock.dart';
import 'package:meta/meta.dart';

/// The bytes one read asks the system for. A read of 16 MiB in slices of this
/// length takes as long as in one call, and in slices of 256 KiB a third longer.
const int _readChunk = 1024 * 1024;

/// The bytes of one piece of a stream, the size `File.openRead` reads by.
const int _streamPiece = 64 * 1024;

/// The behavior every file system class shares: the file operations that use
/// `dart:io` alone. A system's class extends it and supplies the ones that need
/// its own calls (locks, links, the flush); there is no default for those.
abstract class DartIoFileSystemOs implements FileSystemOs {
  /// Creates the shared behaviour with its long calls under [longCalls]: the
  /// limit of this isolate, unless a test gives its own.
  DartIoFileSystemOs({CallLimit? longCalls})
    : _longCalls = longCalls ?? sharedCallLimit;

  final CallLimit _longCalls;

  /// Runs before the listing of each folder that a recursive listing enters.
  /// A test sets it to make another instance's change land between two levels.
  @visibleForTesting
  Future<void> Function(String childPath)? beforeChildListing;

  /// The folder a failed listing names, in cellar's form, for the question
  /// whether that folder is gone. The system's own error path may name more
  /// than the folder (see the Windows port).
  String folderOfListingError(String errorPath) => errorPath;

  /// Answers the listing of a folder in place of `dart:io`, so a test can make
  /// the system fail a listing whose folder is there.
  @visibleForTesting
  Stream<FileSystemEntity> Function(String path, {required bool recursive})?
  listSourceForTesting;

  /// Runs after a delete has checked that the file exists and before it
  /// deletes: a test removes the file there, as another instance would.
  @visibleForTesting
  Future<void> Function(String path)? beforeDelete;

  @override
  String systemPath(String path) => path;

  @override
  Uri fileUri(String path) => Uri.file(systemPath(path));

  @override
  bool get dropsTrailingDots => false;

  @override
  bool get olderWriteDeletedFirst => false;

  // The host's form, not the port's: `dart:io` of the host takes the path, and
  // a port of one system is tested on another. A host is Windows when its
  // working folder does not start with `/`: a Windows folder begins with a
  // drive letter, every other system's with `/`.
  @override
  String baseOf(String given) {
    final cwd = Directory.current.path;
    return baseForm(given, windows: !cwd.startsWith('/'), cwd: cwd);
  }

  @override
  bool get cacheRootIsCleanedFileByFile => false;

  @override
  Future<void> overwriteFile(String path, Uint8List bytes) async {
    final file = await File(path).open(mode: FileMode.append);
    try {
      await file.setPosition(0);
      await file.writeFrom(bytes);
    } finally {
      await file.close();
    }
  }

  @override
  Future<HeldFile?> holdOpen(String path) async => null;

  @override
  Future<void> setModified(String path, DateTime time) =>
      File(path).setLastModified(time);

  @override
  DateTime now() => systemClock.now();

  @override
  Duration monotonic() => systemClock.monotonic();

  @override
  Future<void> deleteFile(String path) async {
    // POSIX unlink succeeds with open handles; the file persists until
    // the last one closes.
    final file = File(path);
    if (!await file.exists()) return;
    await beforeDelete?.call(path);
    try {
      await file.delete();
    } on FileSystemException catch (error, stack) {
      if (await isGoneNow(this, path)) return;
      Error.throwWithStackTrace(error, stack);
    }
  }

  @override
  Future<void> renameOver(String fromPath, String toPath) async {
    // POSIX rename replaces atomically.
    await File(fromPath).rename(toPath);
  }

  @override
  Future<void> renameFolder(String fromPath, String toPath) async {
    await Directory(fromPath).rename(toPath);
  }

  @override
  bool isFolderInUse(FileSystemException error) => false;

  /// `dart:io` names a missing file or folder with [PathNotFoundException].
  @override
  bool isAbsent(FileSystemException error) => error is PathNotFoundException;

  /// Removes the tombstones a delete left under [baseDir] on any system: a file
  /// held open at its delete is renamed to a tombstone, and removed here once
  /// the holder lets go. A name that only holds the marker is an object's that
  /// an earlier build stored, and stays.
  @override
  Future<void> sweepTombstones(
    String baseDir, {
    required bool Function(String path) isTombstone,
  }) async {
    if (!await folderExists(baseDir)) return;
    await for (final entry in listFolder(baseDir, recursive: true)) {
      if (!entry.isFile || !isTombstone(entry.path)) continue;
      try {
        await File(entry.path).delete();
      } on FileSystemException {
        // Still held by something. Try again next sweep.
      }
    }
  }

  @override
  Future<List<String>> createFolder(String path) async {
    final missing = <String>[];
    var folder = Directory(path);
    while (!await folder.exists()) {
      missing.add(folder.path);
      final parent = folder.parent;
      if (parent.path == folder.path) break;
      folder = parent;
    }
    if (missing.isEmpty) return missing;
    await Directory(path).create(recursive: true);
    return missing.reversed.toList();
  }

  @override
  Future<bool> fileExists(String path) => File(path).exists();

  @override
  Future<bool> sameFile(String pathA, String pathB) =>
      FileSystemEntity.identical(pathA, pathB);

  @override
  Future<bool> folderExists(String path) => Directory(path).exists();

  @override
  Future<FileFacts?> statFile(String path) async {
    final stat = await File(path).stat();
    if (stat.type != FileSystemEntityType.file) return null;
    return FileFacts(size: stat.size, modified: stat.modified);
  }

  @override
  Future<DateTime?> statFolder(String path) async {
    final stat = await Directory(path).stat();
    return stat.type == FileSystemEntityType.directory ? stat.modified : null;
  }

  @override
  Future<Uint8List> readFile(String path) async {
    final raf = await File(path).open();
    try {
      final length = await raf.length();
      return await _longCalls.runMoving(length, () => _readUpTo(raf, length));
    } finally {
      await raf.close();
    }
  }

  /// The next [wanted] bytes of [raf], or fewer when the file ends first.
  ///
  /// They are read in slices into one list: one read of a large file hands all
  /// of it over in one step of this isolate, which takes longer for more data.
  static Future<Uint8List> _readUpTo(RandomAccessFile raf, int wanted) async {
    if (wanted <= _readChunk) return raf.read(wanted);
    final bytes = Uint8List(wanted);
    for (var got = 0; got < wanted;) {
      final end = min(got + _readChunk, wanted);
      final count = await raf.readInto(bytes, got, end);
      if (count == 0) return bytes.sublist(0, got);
      got += count;
    }
    return bytes;
  }

  @override
  Future<Uint8List> readFilePrefix(String path, {required int max}) async {
    final raf = await File(path).open(mode: FileMode.read);
    try {
      return await raf.read(max);
    } finally {
      await raf.close();
    }
  }

  @override
  Stream<List<int>> openRead(String path) =>
      _PieceReads(path, _longCalls).pieces;

  @override
  Future<Uint8List> readFileRange(
    String path, {
    required int start,
    required int length,
  }) async {
    final raf = await File(path).open(mode: FileMode.read);
    try {
      await raf.setPosition(start);
      return await _longCalls.runMoving(length, () async {
        if (length <= _readChunk) return raf.read(length);
        final left = max(0, await raf.length() - start);
        return _readUpTo(raf, min(length, left));
      });
    } finally {
      await raf.close();
    }
  }

  @override
  Future<void> writeFile(String path, Uint8List bytes) async {
    await _longCalls.runMoving(
      bytes.length,
      () => File(path).writeAsBytes(bytes),
    );
  }

  @override
  Future<FileWriter> openWrite(String path) async =>
      _IoFileWriter(await File(path).open(mode: FileMode.write), _longCalls);

  @override
  Future<void> copyFile(String fromPath, String toPath) async {
    await _longCalls.run(() => File(fromPath).copy(toPath));
  }

  /// One recursive `Directory.list`, with each error taken where it arrives.
  ///
  /// It is not an `await for` over the listing: that ends at the first error,
  /// and a recursive listing goes on after a folder that vanished, so the
  /// `await for` would hide every sibling of that folder. Here a folder that is
  /// gone is dropped and the listing goes on. A folder is gone when the system
  /// says `PathNotFoundException`, or when no folder and no file is left at its
  /// path: that second question is asked after the error, since the handler
  /// must answer at once. Any other error ends the listing for the caller.
  @override
  Stream<FolderEntry> listFolder(String path, {required bool recursive}) {
    final out = StreamController<FolderEntry>();
    StreamSubscription<FileSystemEntity>? sub;
    var settled = Future<void>.value();
    out.onListen = () {
      sub = _longCalls
          .listing(
            listSourceForTesting?.call(path, recursive: recursive) ??
                Directory(path).list(recursive: recursive, followLinks: false),
          )
          .listen(
            (entity) {
              if (entity is File) {
                out.add(FolderEntry(path: entity.path, isFile: true));
              } else if (entity is Directory) {
                out.add(FolderEntry(path: entity.path, isFile: false));
                final before = beforeChildListing;
                // The listing waits for the hook, so a folder it removes is
                // never listed.
                if (recursive && before != null) {
                  sub!.pause(before(entity.path));
                }
              }
            },
            onError: (Object error, StackTrace stack) {
              settled = settled.then((_) async {
                final failed = error is FileSystemException
                    ? folderOfListingError(error.path ?? path)
                    : path;
                try {
                  if (await isGoneNow(this, failed)) return;
                  out.addError(error, stack);
                } catch (other, otherStack) {
                  out.addError(other, otherStack);
                }
              });
            },
            onDone: () => settled.then((_) => out.close()),
          );
    };
    out.onPause = () => sub?.pause();
    out.onResume = () => sub?.resume();
    out.onCancel = () => sub?.cancel();
    return out.stream;
  }

  @override
  Stream<String> linksUnder(String path) async* {
    try {
      final entities = _longCalls.listing(
        Directory(path).list(recursive: true, followLinks: false),
      );
      await for (final entity in entities) {
        if (entity is Link) yield entity.path;
      }
    } on FileSystemException catch (error, stack) {
      final failed = folderOfListingError(error.path ?? path);
      if (!await isGoneNow(this, failed)) {
        Error.throwWithStackTrace(error, stack);
      }
    }
  }

  @override
  Future<void> deleteFolder(String path, {required bool recursive}) async {
    final folder = Directory(path);
    if (!recursive) {
      await folder.delete();
    } else {
      await _longCalls.run(() => folder.delete(recursive: true));
    }
  }

  @override
  Future<String> createTempFolder(String prefix) async =>
      (await Directory.systemTemp.createTemp(prefix)).path;

  /// Opened for each lock, unless a system's class keeps it open.
  @override
  LockFile openLockFile(String path) => ReopenedLockFile(this, path);

  /// Creates the lock file at [path] with the folders above it; the lock
  /// classes call it only when opening the file failed.
  Future<void> createLockFile(String path) =>
      File(path).create(recursive: true);

  /// Locks are supported unless a POSIX class finds `flock` missing.
  @override
  bool get lockSupported => true;
}

class _IoFileWriter implements FileWriter {
  _IoFileWriter(this._file, this._longCalls);

  final RandomAccessFile _file;
  final CallLimit _longCalls;

  @override
  Future<void> add(List<int> bytes) {
    final file = _file;
    return _longCalls.run(() => file.writeFrom(bytes));
  }

  /// The close of a file just written is a long call of any size: beside many
  /// large writes it waits for the disk, for up to 0.2 s.
  @override
  Future<void> close() {
    final file = _file;
    return _longCalls.run(() => file.close());
  }
}

/// The content of one file as a stream: a loop of reads, each with a place of
/// its own under the limit, so a stream that nobody reads from holds none.
///
/// It keeps the ways of `File.openRead`: the next piece is asked for while the
/// listener has the last one, no read begins while the listener pauses, a
/// cancel closes the file as soon as no read is under way, and a failure is the
/// stream's last event, as the open or the read gave it.
final class _PieceReads {
  _PieceReads(this._path, this._longCalls);

  final String _path;
  final CallLimit _longCalls;
  late final StreamController<List<int>> _out = StreamController<List<int>>(
    sync: true,
    onListen: _open,
    onResume: _next,
    onCancel: () {
      _over = true;
      return _close();
    },
  );

  /// The open or the read under way, which a close has to wait for.
  Future<void> _underWay = Future<void>.value();
  RandomAccessFile? _file;
  bool _asked = false;
  bool _over = false;
  Future<void>? _closed;

  Stream<List<int>> get pieces => _out.stream;

  void _open() {
    final opened = File(_path).open().then((file) => _file = file);
    _underWay = opened;
    unawaited(opened.then((_) => _next(), onError: _fail));
  }

  void _next() {
    if (_file == null || _asked || _over || _out.isPaused) return;
    _asked = true;
    unawaited(_longCalls.run(_read).then(_take, onError: _fail));
  }

  /// The next piece, empty at the end of the file; null when the listener
  /// paused or left while the read waited for its place.
  Future<Uint8List?> _read() async {
    if (_over || _out.isPaused) return null;
    final read = _file!.read(_streamPiece);
    _underWay = read;
    return read;
  }

  void _take(Uint8List? piece) {
    _asked = false;
    if (_over) return;
    if (piece != null && piece.isEmpty) {
      unawaited(_end());
      return;
    }
    _next();
    if (piece != null) _out.add(piece);
  }

  void _fail(Object error, StackTrace stack) {
    if (_over) return;
    _out.addError(error, stack);
    unawaited(_end());
  }

  Future<void> _end() async {
    _over = true;
    await _close();
    await _out.close();
  }

  Future<void> _close() => _closed ??= () async {
    try {
      await _underWay;
    } catch (_) {
      // The stream has told of it, or its listener has left.
    }
    try {
      await _file?.close();
    } catch (error, stack) {
      _out.addError(error, stack);
    }
  }();
}
