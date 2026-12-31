/// The file-system port of `FileSystemBackend`.
///
/// One path form runs inside cellar: a path is absolute, uses `/` between names
/// and ends in no separator. The port takes and gives only that form, and
/// `systemPath()` is the one way out to an app.
///
/// A system cellar does not claim gets `unsupportedSystem`'s refusal: the
/// selector, `currentFileSystemOs()`, names every system the support model
/// claims and throws `UnsupportedError` for any other, at open, before anything
/// is written.
///
/// Every file operation the backend performs goes through this interface,
/// and it speaks paths and the small value types below, never a `dart:io`
/// type, so an implementation needs no real file. The backend body is
/// OS-blind: `DartIoFileSystemOs` carries the behaviour `dart:io` shares, and
/// each system's class under `platform/` or `shared/` supplies the rest.
///
/// The port answers how a file is stored on an operating system, never
/// where an app keeps its data: every path arrives from the caller, and no
/// method here finds a folder (`docs/ARCHITECTURE.md`, "How and where").
///
/// Errors are the ones `dart:io` throws, chiefly [FileSystemException];
/// an implementation that is not backed by `dart:io` throws the same type
/// for the same condition.
library;

import 'dart:async';
import 'dart:ffi' show Finalizable;
import 'dart:io';
import 'dart:typed_data';

import 'package:cellar/src/contract/durability.dart';
import 'package:cellar/src/foundation/crc32.dart';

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

/// A file opened for writing.
abstract interface class FileWriter {
  /// Appends [bytes], and completes when the filesystem has them: a caller that
  /// waits may fill the same buffer again, and holds one chunk at a time
  /// however fast its source is.
  Future<void> add(List<int> bytes);

  /// Finish the write; completes when every byte has been handed to the
  /// filesystem.
  Future<void> close();
}

/// A file the port keeps open, and the path that names it meanwhile.
typedef HeldFile = ({String path, Future<void> Function() close});

/// How long `retryLock` waits for a lock another instance holds, by default.
const Duration storeLockWait = Duration(seconds: 30);

/// An exclusive lock on a file, held until [release]. Every instance on the
/// machine that locks the same file sees it.
///
/// A lock that nobody can release any more is closed: by the collection that
/// finds it unreachable, or by the end of its isolate. So whoever needs a lock
/// held keeps it, or its [release], where the program reads it again.
///
/// It is [Finalizable] so that a local variable is such a place: a variable
/// whose static type includes [Finalizable] keeps its value alive to the end
/// of its block, also after its last use, where the compiler would drop any
/// other. A variable typed `Object`, `dynamic` or a type of the caller's own
/// has no such promise.
abstract interface class StoreLock implements Finalizable {
  /// Gives the lock up. Calling it again does nothing.
  Future<void> release();
}

/// A lock file that is locked many times: opened once where the system can keep
/// it open, and for each lock where that wins nothing.
///
/// Two of them on one path exclude each other, in one isolate as in two. Of one
/// of them, one lock is out at a time: a second [lock] waits for the first's
/// release, also when both are shared.
abstract interface class LockFile {
  /// Takes the lock as [FileSystemOs.lockFile] does, with the same errors, on
  /// the file that is at the path now: also when it was deleted and made again
  /// since the last lock. Release it: a lock that is only dropped keeps this
  /// lock file locked until [close].
  Future<StoreLock> lock({Duration wait = storeLockWait, bool shared = false});

  /// Closes the file. A file that is still open is closed too by the collection
  /// that finds this object unreachable, and by the end of its isolate.
  Future<void> close();
}

/// Every file operation of `FileSystemBackend`, by path.
abstract interface class FileSystemOs {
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

  /// Whether an earlier build deleted the object a streamed write replaced
  /// before it renamed the new one into its place, as it did on Windows, where
  /// a rename over a file was refused. A write that stopped between the two
  /// left its temp as the only copy of the object.
  bool get olderWriteDeletedFirst;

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

  /// Whether a change in the folder [first], flushed at `Durability.relaxed`,
  /// survives every power cut that a later change in the folder [then]
  /// survives. [then] is null for a place this system does not know.
  ///
  /// It does where a flushed change is on the disk, wherever the later one is.
  /// Where a flush only orders, it does on one device alone: nothing orders the
  /// writes of two.
  Future<bool> keepsOrder(String first, {required String? then});

  /// Whether [error], thrown by a read or a look at a path, says the path names
  /// no file or folder. The system's own error for it differs; each OS class
  /// answers for its own, so a store never has to know what a missing file looks
  /// like.
  bool isAbsent(FileSystemException error);

  /// Whether [error], thrown by a call that puts a name into a folder, says that
  /// a name on the way is absent. It is narrower than [isAbsent]: a name that the
  /// system refuses is not absent.
  bool isFolderGone(FileSystemException error);

  /// Whether [error], thrown by a call that puts a name into a folder, is one the
  /// system also gives while another call removes that folder. It has other
  /// meanings, so it proves nothing until the folder is seen to be missing.
  bool mayBeFolderGoing(FileSystemException error);

  /// Whether [error] says the system refused a path as too long: a name or a
  /// whole path over the limit the system keeps. The numbers differ between
  /// operating systems, so each OS class answers for its own.
  bool isPathTooLong(FileSystemException error);

  /// Whether [pathA] and [pathB] name one file: two names of the same file on
  /// one filesystem, which a rename between them leaves as they are. Two files
  /// that hold the same bytes are two files. Both paths must exist; a missing
  /// one throws a `FileSystemException`. A caller may rely on `true` only for
  /// two names of one file, and on `false` for two files; a link to a file is
  /// not the file, and cellar never stores an object as a link.
  Future<bool> sameFile(String pathA, String pathB);

  /// Deletes every file under [baseDir] that [isTombstone] says is a tombstone:
  /// what a delete of an open file leaves on Windows. A file that is still open
  /// stays for the next sweep. The port knows no name of its own here: the
  /// caller asks the format.
  Future<void> sweepTombstones(
    String baseDir, {
    required bool Function(String path) isTombstone,
  });

  /// Exclude [directoryPath] from the OS backup mechanism (iCloud,
  /// Time Machine, …). Returns true when an exclusion was applied;
  /// false when this OS has no such concept.
  Future<bool> excludeFromBackup(String directoryPath);

  /// Take off the exclusion [excludeFromBackup] set on [directoryPath], but
  /// only when cellar set it: a folder excluded by someone else keeps its
  /// exclusion. Throws a `FileSystemException` when the OS refuses to remove
  /// the exclusion or its mark, leaving the exclusion for the next open. A
  /// no-op where the OS has no backup exclusion.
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

  /// The paths of the links under the folder at [path], at any depth: what
  /// [listFolder] leaves out. A link is not followed. On Windows a junction is
  /// one too. A folder that is gone has none. Asked where leaving a link out
  /// loses it, as a copy of a tree does.
  Stream<String> linksUnder(String path);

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
  /// handle that holds nothing and [lockSupported] becomes false. That is
  /// decided before the first lock is answered and never after: a system that
  /// has answered one lock has locks, and a later failure of a lock call is
  /// this call's own error. `ENOLCK` alone may be a passing lack of memory, so
  /// a first lock that gets it is asked for again for up to a second, also by a
  /// caller that does not wait.
  ///
  /// A lock on a file that another instance deleted while it was held open
  /// excludes nobody. So a lock file is never deleted, but for an owner's: that
  /// one goes through [deleteFreeLock] alone, and its owner looks for its name
  /// once it holds the lock.
  Future<StoreLock> lockFile(
    String path, {
    Duration wait = storeLockWait,
    bool shared = false,
  });

  /// The lock file at [path], for a file that is locked at every commit and
  /// whose content is written under that lock. Nothing is opened before its
  /// first lock.
  LockFile openLockFile(String path);

  /// Whether nobody holds the lock of the file at [path], asked without
  /// waiting. It makes no file: a missing one, and one that cannot be asked,
  /// is not known to be free, which answers false. Null where the system has
  /// no file locks, so that nothing is known.
  Future<bool?> isLockFree(String path);

  /// Deletes the lock file at [path] when nobody holds its lock, and answers
  /// whether it did. On POSIX it holds the lock while it deletes the name, so
  /// an instance that is granted the lock either still has the file's name or
  /// finds the name gone. On Windows a file that is open refuses the delete.
  /// Where the system has no file locks it deletes the file.
  Future<bool> deleteFreeLock(String path);

  /// False once [lockFile] found that the system has no file locks here.
  bool get lockSupported;

  /// Whether the system may delete files in its cache root one at a time when
  /// space runs low. A volume cannot survive a partial delete; a storage
  /// deleted whole is not such a place.
  bool get cacheRootIsCleanedFileByFile;

  /// This system's own CRC-32, or null where it has none that cellar may call.
  /// It gives the value the tables of `Crc32` give, and only the time differs.
  SystemCrc32? get systemCrc32;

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
