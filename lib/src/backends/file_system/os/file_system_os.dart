/// The file-system port of `FileSystemBackend`.
///
/// One path form runs inside cellar: a path is absolute, uses `/` between names
/// and ends in no separator. The port takes and gives only that form, and
/// `systemPath()` is the one way out to an app.
///
/// A system cellar does not claim gets [unsupportedSystem]'s refusal: the
/// selector names every system the support model claims and throws
/// `UnsupportedError` for any other, at open, before anything is written.
///
/// Every file operation the backend performs goes through this interface,
/// and it speaks paths and the small value types below, never a `dart:io`
/// type, so an implementation needs no real file. The backend body is
/// OS-blind: [DefaultFileSystemOs] carries the common behavior,
/// [PosixFileSystemOs] the POSIX calls; each OS class extends one and
/// overrides ONLY its own quirk.
/// [FileSystemOs.current] is the single runtime platform branch in the
/// entire package.
///
/// The port answers how a file is stored on an operating system, never
/// where an app keeps its data: every path arrives from the caller, and no
/// method here finds a folder (`docs/ARCHITECTURE.md`, "How and where").
///
/// Errors are the ones `dart:io` throws, chiefly [FileSystemException];
/// an implementation that is not backed by `dart:io` throws the same type
/// for the same condition.
///
/// `dart:io` only — imported solely by the native implementation.
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:cellar/src/backends/file_system/file_system_paths.dart'
    show baseForm, nameOf;
import 'package:cellar/src/backends/file_system/os/platform/android/android_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/platform/ios/ios_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/platform/macos/macos_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/platform/windows/windows_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/shared/unix/unix_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/store_lock.dart';
import 'package:cellar/src/backends/file_system/os/unsupported_system.dart';
import 'package:cellar/src/contract/durability.dart';
import 'package:cellar/src/foundation/clock.dart';
import 'package:cellar/src/rules/reserved_key_names.dart' show tombstoneSuffix;
import 'package:meta/meta.dart';

export 'package:cellar/src/backends/file_system/os/store_lock.dart'
    show LockBusy, NoStoreLock, StoreLock, retryLock, storeLockWait;

/// Size and modification time of a file.
final class FileFacts {
  /// Facts of one file.
  const FileFacts({required this.size, required this.modified});

  /// Length in bytes.
  final int size;

  /// Time of the last modification.
  final DateTime modified;
}

/// One entry of a folder listing.
final class FolderEntry {
  /// An entry at [path]; a folder when [isFile] is false.
  const FolderEntry({required this.path, required this.isFile});

  /// The entry's path, as the listing reached it.
  final String path;

  /// True for a file, false for a folder.
  final bool isFile;
}

/// [path] with every `/` replaced by `\`, the separator a Windows path
/// uses. A `/` is never part of a Windows file name, so nothing is lost.
String windowsSeparators(String path) => path.replaceAll('/', r'\');

/// A file opened for writing; bytes are buffered until [close] completes.
abstract interface class FileWriter {
  /// Append [bytes].
  void add(List<int> bytes);

  /// Finish the write; completes when every byte has been handed to the
  /// filesystem.
  Future<void> close();
}

/// A file the port keeps open, and the path that names it meanwhile.
typedef HeldFile = ({String path, Future<void> Function() close});

/// The system name or port a test models with [onOperatingSystem] or
/// [withFileSystemOs], or null to read the process's own.
final Object _operatingSystemKey = Object();

/// The file-system port for [system], the name `Platform.operatingSystem`
/// spells (for example `'linux'`), or the refusal of [unsupportedSystem]
/// when cellar does not claim it.
FileSystemOs _fileSystemOsFor(String system) {
  switch (system) {
    case 'windows':
      return WindowsFileSystemOs();
    case 'macos':
      return MacosFileSystemOs();
    case 'ios':
      return IosFileSystemOs();
    case 'android':
      return AndroidFileSystemOs();
    case 'linux':
      return PosixFileSystemOs();
    default:
      unsupportedSystem(system);
  }
}

/// Runs [body] as a process on [system], the name `Platform.operatingSystem`
/// spells (for example `'fuchsia'`): inside it [FileSystemOs.current] selects
/// for [system], and a system cellar does not claim gets
/// [unsupportedSystem]'s refusal. Only the VM tests call it: it models a
/// system this machine is not.
@visibleForTesting
T onOperatingSystem<T>(String system, T Function() body) =>
    runZoned(body, zoneValues: {_operatingSystemKey: system});

/// Runs [body] with [os] as [FileSystemOs.current]: a test models the port
/// itself, as `fileSystemBackendWithSeams` does for one backend. Only the VM
/// tests call it.
@visibleForTesting
T withFileSystemOs<T>(FileSystemOs os, T Function() body) =>
    runZoned(body, zoneValues: {_operatingSystemKey: os});

/// Every file operation of `FileSystemBackend`, by path.
abstract interface class FileSystemOs {
  /// The implementation for the system this process is running on, or the
  /// refusal of [unsupportedSystem] for a system cellar does not claim.
  static FileSystemOs current() {
    final chosen = Zone.current[_operatingSystemKey];
    if (chosen is FileSystemOs) return chosen;
    return _fileSystemOsFor(chosen as String? ?? Platform.operatingSystem);
  }

  /// The path as this system writes it. Cellar joins with `/` inside; every
  /// path that leaves cellar goes through here.
  String systemPath(String path);

  /// The `file:` URI of [path], made by this system's rules for its paths: a
  /// handle's URI is built here, never from the text of its path elsewhere.
  Uri fileUri(String path);

  /// Whether this system drops the trailing dots of a name: Windows does, for a
  /// path without `\\?\`. An earlier build wrote such
  /// names as they were given, so its files lack the dots.
  bool get dropsTrailingDots;

  /// The base folder in the form cellar uses: absolute, `/` between names, no
  /// trailing or doubled separator and no `.` name. The backend asks once, at
  /// its opening, and works with the answer.
  String baseOf(String given);

  /// Delete the file at [path] with POSIX-equivalent semantics: succeeds
  /// even while another handle holds the file open. No-op when absent.
  Future<void> deleteFile(String path);

  /// Rename [fromPath] onto [toPath], replacing any existing file — the
  /// promote step of an atomic write.
  Future<void> renameOver(String fromPath, String toPath);

  /// Rename the folder at [fromPath], with everything in it, to [toPath], a
  /// path that does not exist and whose parent does. The rename is one step:
  /// a crash leaves the folder at the old name or at the new one. Files in it
  /// that another handle holds open keep working on POSIX, where the handle
  /// follows the file; on Windows the rename fails while any is open, and
  /// [isFolderInUse] says so.
  Future<void> renameFolder(String fromPath, String toPath);

  /// Whether [error], thrown by [renameFolder], says the folder was not
  /// renamed because a file in it is open in another handle. POSIX never
  /// says it: a rename there does not look at open files. The numbers differ
  /// between operating systems, so each OS class answers for its own.
  bool isFolderInUse(FileSystemException error);

  /// Whether [error], thrown by [renameFolder], says the two paths are on
  /// different filesystems, so the folder cannot be renamed and must be
  /// copied.
  bool isCrossDevice(FileSystemException error);

  /// Whether [error] says the system refused a path as too long: a name or a
  /// whole path over the limit the system keeps. The numbers differ between
  /// operating systems, so each OS class answers for its own.
  bool isPathTooLong(FileSystemException error);

  /// Whether [pathA] and [pathB] name one file: two names of the same file on
  /// one filesystem, which a rename between them leaves as they are. Two files that
  /// hold the same bytes are two files. Both paths must exist; a missing one
  /// throws a `FileSystemException`. A caller may rely on `true` only for two
  /// names of one file, and on `false` for two files; a link to a file is not
  /// the file, and cellar never stores an object as a link.
  Future<bool> sameFile(String pathA, String pathB);

  /// Reap deferred-delete leftovers under [baseDir], if this OS produces
  /// any. Safe to call any time.
  Future<void> sweepTombstones(String baseDir);

  /// Exclude [directoryPath] from the OS backup mechanism (iCloud,
  /// Time Machine, …). Returns true when an exclusion was applied;
  /// false when this OS has no such concept.
  Future<bool> excludeFromBackup(String directoryPath);

  /// Take over an exclusion already on [directoryPath]: when the folder is
  /// excluded and carries no mark of cellar's, mark it as cellar's so
  /// [removeOwnExclusion] can take it off. Throws a `FileSystemException` when
  /// the OS refuses to mark it, leaving the takeover for the next open. A
  /// no-op where the OS has no backup exclusion.
  Future<void> takeOverBackupExclusion(String directoryPath);

  /// Take off the exclusion [excludeFromBackup] set on [directoryPath], but only
  /// when cellar set it: a folder excluded by someone else keeps its exclusion.
  /// Throws a `FileSystemException` when the OS refuses to remove the exclusion
  /// or its mark, leaving the exclusion for the next open. A no-op where the OS
  /// has no backup exclusion.
  Future<void> removeOwnExclusion(String directoryPath);

  /// Create the folder at [path] and any missing parents; no-op when it
  /// exists. Returns the folders it created, outermost first; empty when
  /// the folder existed. The caller flushes the parent of each one.
  Future<List<String>> createFolder(String path);

  /// Whether a file (a link to one included) exists at [path].
  Future<bool> fileExists(String path);

  /// Whether a folder (a link to one included) exists at [path].
  Future<bool> folderExists(String path);

  /// Size and modification time of the file at [path]; null when nothing
  /// is there or it is not a file.
  Future<FileFacts?> statFile(String path);

  /// The modification time of the folder at [path], the last time an entry
  /// was added to it or removed from it; null when nothing is there or it is
  /// not a folder.
  Future<DateTime?> statFolder(String path);

  /// The whole content of the file at [path].
  Future<Uint8List> readFile(String path);

  /// The first [max] bytes of the file at [path], or fewer when the file ends
  /// first. One open, one read and one close, with no length: a shorter answer
  /// than [max] is the whole file.
  Future<Uint8List> readFilePrefix(String path, {required int max});

  /// The content of the file at [path] as a stream.
  Stream<List<int>> openRead(String path);

  /// [length] bytes of the file at [path] from byte [start]; fewer when
  /// the file ends first.
  Future<Uint8List> readFileRange(
    String path, {
    required int start,
    required int length,
  });

  /// Create or truncate the file at [path] and write [bytes]. Does not
  /// flush: the data is pending until [flush] makes it durable.
  Future<void> writeFile(String path, Uint8List bytes);

  /// Open the file at [path] for writing, created or truncated. Does not
  /// flush on close.
  Future<FileWriter> openWrite(String path);

  /// Copy the file at [fromPath] to [toPath], overwriting. Does not
  /// flush the copy.
  Future<void> copyFile(String fromPath, String toPath);

  /// List the folder at [path] without following links. Files and folders
  /// are reported; links are not. A folder that is gone lists as empty, also
  /// one that goes while it is listed.
  Stream<FolderEntry> listFolder(String path, {required bool recursive});

  /// Delete the folder at [path]; with [recursive], its content too.
  Future<void> deleteFolder(String path, {required bool recursive});

  /// Create a new, uniquely named folder under the system temp folder
  /// whose name starts with [prefix]; returns its path.
  Future<String> createTempFolder(String prefix);

  /// Makes the data of [files], then the entries of [folders], reach the disk
  /// to [level]. Throws [FileSystemException] when a flush fails; the caller
  /// must treat the write as failed and must not retry the flush.
  Future<void> flush({
    required List<String> files,
    required List<String> folders,
    required Durability level,
  });

  /// Makes [linkPath] a second name of the file at [existingPath]: the same
  /// bytes, no copy. Throws a [PathNotFoundException] when [existingPath]
  /// names no file, and a [FileSystemException] carrying the system's error
  /// when the filesystem or the system refuses links.
  Future<void> hardLink(String existingPath, String linkPath);

  /// Opens the file at [path] for reading and keeps it open: `path` of the
  /// answer names that file, and goes on naming it after a rename over [path]
  /// or a delete of it, until `close` is called. Null on a system that gives
  /// an open file no path of its own. Throws a [FileSystemException] when the
  /// file cannot be opened.
  Future<HeldFile?> holdOpen(String path);

  /// Whether [error] says the disk has no room left or the user is over
  /// their quota, by the error number of this OS (see
  /// [FileSystemException.osError]). The numbers differ between operating
  /// systems, so each OS class answers for its own.
  bool isStoreFull(FileSystemException error);

  /// Whether [error] says the volume is mounted read-only, by the error number
  /// of this OS (see [FileSystemException.osError]). The numbers differ between
  /// operating systems, so each OS class answers for its own.
  bool isReadOnlyVolume(FileSystemException error);

  /// Whether [error], thrown by a flush of a folder above the bucket, says the
  /// system cannot flush that folder at all: a folder it does not let this
  /// process open, a read-only volume, an argument or an operation it does
  /// not support. Such a folder has no pending names of ours to make durable.
  /// The numbers differ between operating systems, so each OS class answers
  /// for its own.
  bool isFlushRefusal(FileSystemException error);

  /// Writes [bytes] at offset 0 of the existing file at [path], in one write
  /// call, without truncating it and without flushing: a process killed
  /// meanwhile leaves the old bytes or the new ones, never an empty file.
  Future<void> overwriteFile(String path, Uint8List bytes);

  /// Opens the file at [path] and takes a lock on it that every instance on the
  /// machine sees, in this process and in others: exclusive, or shared when
  /// [shared] (shared locks run together, an exclusive one is alone). A file
  /// that is not there is created first, with the folders above it, and opened
  /// once more. The lock belongs to the open file, so two isolates of one
  /// process exclude each other too. The lock is the file's, never the
  /// content's: the file stays readable and writable through other handles.
  ///
  /// It never blocks the isolate: it asks without waiting and, while the lock
  /// is held, asks again after a short pause that grows from 50 microseconds
  /// to 5 milliseconds. After [wait] it throws a [FileSystemException]: the
  /// store is busy. Where the system says it has no file locks, it answers a
  /// handle that holds nothing and [lockSupported] becomes false.
  ///
  /// A lock file is never deleted: a lock on a file that another instance
  /// deleted while it held it open would exclude nobody.
  Future<StoreLock> lockFile(
    String path, {
    Duration wait = storeLockWait,
    bool shared = false,
  });

  /// False once [lockFile] found that the system has no file locks here.
  bool get lockSupported;

  /// Whether the system may delete files in its cache root one at a time when
  /// space runs low. A volume cannot survive a partial delete; a storage
  /// deleted whole is not such a place.
  bool get cacheRootIsCleanedFileByFile;

  /// Sets the modification time of the file at [path] to [time].
  Future<void> setModified(String path, DateTime time);

  /// The device's current time.
  DateTime now();

  /// The time elapsed since the operating system's clock started: it never
  /// goes back, so a wait is measured with it.
  Duration monotonic();
}

/// Whether nothing is left at [path] now: no folder and no file. A step that
/// failed on [path] asks this before it counts the failure as "already gone".
Future<bool> isGoneNow(FileSystemOs os, String path) async =>
    !await os.folderExists(path) && !await os.fileExists(path);

/// The behavior every file system class shares: the file operations that use
/// `dart:io` alone. A system's class extends it and supplies the ones that need
/// its own calls (locks, links, the flush); there is no default for those.
abstract class DefaultFileSystemOs implements FileSystemOs {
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

  /// Runs after a delete has checked that the file exists and before it deletes:
  /// a test removes the file there, as another instance would.
  @visibleForTesting
  Future<void> Function(String path)? beforeDelete;

  /// `ENOSPC`, "No space left on device", on Linux and Android
  /// (`asm-generic/errno-base.h`: `#define ENOSPC 28`).
  static const int linuxNoSpace = 28;

  /// `EDQUOT`, "Quota exceeded", on Linux and Android
  /// (`asm-generic/errno.h`: `#define EDQUOT 122`).
  static const int linuxOverQuota = 122;

  /// `EPERM`, `EACCES`, `EINVAL`, `EROFS` and `EOPNOTSUPP` (= `ENOTSUP`) on
  /// Linux and Android (`asm-generic/errno-base.h`, `errno.h`).
  static const List<int> linuxFlushRefusals = [1, 13, 22, 30, 95];

  @override
  String systemPath(String path) => path;

  @override
  Uri fileUri(String path) => Uri.file(systemPath(path));

  @override
  bool get dropsTrailingDots => false;

  // The host's form, not the port's: `dart:io` of the host takes the path, and
  // a port of one system is tested on another.
  @override
  String baseOf(String given) =>
      baseForm(given, windows: Platform.isWindows, cwd: Directory.current.path);

  @override
  bool isStoreFull(FileSystemException error) {
    final code = error.osError?.errorCode;
    return code == linuxNoSpace || code == linuxOverQuota;
  }

  /// `EROFS`, "Read-only file system", on Linux, Android and Apple platforms
  /// (`asm-generic/errno-base.h` and xnu `bsd/sys/errno.h`: `#define EROFS 30`).
  static const int readOnlyFileSystem = 30;

  @override
  bool isReadOnlyVolume(FileSystemException error) =>
      error.osError?.errorCode == readOnlyFileSystem;

  @override
  bool isFlushRefusal(FileSystemException error) =>
      linuxFlushRefusals.contains(error.osError?.errorCode);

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

  /// `EXDEV`, "Cross-device link", on Linux, Android and Apple platforms
  /// (`asm-generic/errno-base.h` and xnu `bsd/sys/errno.h`:
  /// `#define EXDEV 18`).
  static const int crossDevice = 18;

  @override
  bool isCrossDevice(FileSystemException error) =>
      error.osError?.errorCode == crossDevice;

  /// `ENAMETOOLONG`, "File name too long", on Apple: `bsd/sys/errno.h`,
  /// `#define ENAMETOOLONG 63`.
  static const int pathTooLongApple = 63;

  /// `ENAMETOOLONG`, "File name too long", on Linux and Android:
  /// `asm-generic/errno-base.h`, `#define ENAMETOOLONG 36`.
  static const int pathTooLongLinux = 36;

  @override
  bool isPathTooLong(FileSystemException error) {
    final code = error.osError?.errorCode;
    final expected = Platform.isMacOS || Platform.isIOS
        ? pathTooLongApple
        : pathTooLongLinux;
    return code == expected;
  }

  /// Removes the tombstones a delete left under [baseDir] on any system: a file
  /// held open at its delete is renamed to a tombstone, and removed here once
  /// the holder lets go.
  @override
  Future<void> sweepTombstones(String baseDir) async {
    if (!await folderExists(baseDir)) return;
    await for (final entry in listFolder(baseDir, recursive: true)) {
      if (!entry.isFile || !nameOf(entry.path).contains(tombstoneSuffix)) {
        continue;
      }
      try {
        await File(entry.path).delete();
      } on FileSystemException {
        // Still held by something. Try again next sweep.
      }
    }
  }

  @override
  Future<bool> excludeFromBackup(String directoryPath) async => false;

  @override
  Future<void> takeOverBackupExclusion(String directoryPath) async {}

  @override
  Future<void> removeOwnExclusion(String directoryPath) async {}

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
  Future<Uint8List> readFile(String path) => File(path).readAsBytes();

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
  Stream<List<int>> openRead(String path) => File(path).openRead();

  @override
  Future<Uint8List> readFileRange(
    String path, {
    required int start,
    required int length,
  }) async {
    final raf = await File(path).open(mode: FileMode.read);
    try {
      await raf.setPosition(start);
      return await raf.read(length);
    } finally {
      await raf.close();
    }
  }

  @override
  Future<void> writeFile(String path, Uint8List bytes) async {
    await File(path).writeAsBytes(bytes);
  }

  @override
  Future<FileWriter> openWrite(String path) async =>
      _IoFileWriter(File(path).openWrite());

  @override
  Future<void> copyFile(String fromPath, String toPath) async {
    await File(fromPath).copy(toPath);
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
      sub =
          (listSourceForTesting?.call(path, recursive: recursive) ??
                  Directory(path)
                      .list(recursive: recursive, followLinks: false))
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
  Future<void> deleteFolder(String path, {required bool recursive}) async {
    await Directory(path).delete(recursive: recursive);
  }

  @override
  Future<String> createTempFolder(String prefix) async =>
      (await Directory.systemTemp.createTemp(prefix)).path;

  /// Creates the lock file at [path] with the folders above it; the lock
  /// classes call it only when opening the file failed.
  Future<void> createLockFile(String path) =>
      File(path).create(recursive: true);

  /// Locks are supported unless a POSIX class finds `flock` missing.
  @override
  bool get lockSupported => true;
}

/// The error numbers of a full disk on Apple platforms, which number them
/// differently from Linux. Mixed into the macOS and iOS classes.
mixin AppleStoreFull on DefaultFileSystemOs {
  /// `ENOSPC`, "No space left on device" (xnu `bsd/sys/errno.h`:
  /// `#define ENOSPC 28`).
  static const int noSpace = 28;

  /// `EDQUOT`, "Disc quota exceeded" (xnu `bsd/sys/errno.h`:
  /// `#define EDQUOT 69`).
  static const int overQuota = 69;

  /// `EPERM` 1, `EACCES` 13, `EINVAL` 22, `EROFS` 30, `ENOTSUP` 45 and
  /// `EOPNOTSUPP` 102 on Apple platforms (xnu `bsd/sys/errno.h`).
  static const List<int> appleFlushRefusals = [1, 13, 22, 30, 45, 102];

  @override
  bool isStoreFull(FileSystemException error) {
    final code = error.osError?.errorCode;
    return code == noSpace || code == overQuota;
  }

  @override
  bool isFlushRefusal(FileSystemException error) =>
      appleFlushRefusals.contains(error.osError?.errorCode);
}

class _IoFileWriter implements FileWriter {
  _IoFileWriter(this._sink);

  final IOSink _sink;

  @override
  void add(List<int> bytes) => _sink.add(bytes);

  @override
  Future<void> close() => _sink.close();
}
