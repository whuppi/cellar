import 'dart:async';
import 'dart:io' show FileSystemException;

import 'package:cellar/src/backends/file_system/file_system_paths.dart'
    show parentOf;
import 'package:cellar/src/backends/file_system/os/store_lock.dart'
    show WriterAtWork;
import 'package:cellar/src/backends/file_system/store/commit_gate.dart';
import 'package:cellar/src/backends/file_system/store/leftover_sweep.dart';
import 'package:cellar/src/backends/file_system/store/object_listing.dart';
import 'package:cellar/src/backends/file_system/store/store_context.dart';
import 'package:cellar/src/backends/file_system/store/store_paths.dart';
import 'package:cellar/src/contract/errors.dart';

/// The place of a key on the disk, where an object and a folder of one name
/// exclude each other: what stands there when a body is to take it, and what
/// became of the folder a key needs.
final class KeyPlace {
  /// Made once by the backend, after the parts it works with.
  KeyPlace({
    required this._context,
    required this._leftovers,
    required this._listing,
    required this._paths,
  });
  final StoreContext _context;
  final LeftoverSweep _leftovers;
  final ObjectListing _listing;
  final StorePaths _paths;

  /// How often a call makes the folder of its key again, or looks again at what
  /// stands at its key's path. Another call has to come between two steps each
  /// time for one more round.
  static const int rounds = 16;

  /// Called with the [error] of a step that needs the folder of [path], before
  /// the commit point. A write of a key that is this folder's path, or of one
  /// above it, takes the folder away while it is empty. When that object is
  /// there now, this throws [KeyConflictError]; when nothing is there and the
  /// step failed for that, [FolderTaken]. For any other failure it returns.
  Future<void> refuseTaken(
    String path,
    FileSystemException error,
    StackTrace stack,
  ) async {
    if (await _context.os.folderExists(parentOf(path))) return;
    final key = _paths.keyOfPath(path);
    final above = await _listing.objectAbove(key);
    if (above != null) throw KeyConflictError(key, conflictsWith: above);
    if (_context.os.isAbsent(error)) throw FolderTaken(error, stack);
  }

  /// Renames the body at [bodyPath] over [path], the commit point. When the
  /// path is a folder, the empty folders that deleted objects left there and
  /// what a crash left in them are removed, and the rename goes once more.
  ///
  /// A folder that holds an object is a [KeyConflictError]. Any other file in it
  /// may be a step of another key's commit, delete or move, which holds that
  /// key's lock: a caller that holds the lock files of all keys sees none of
  /// those, and any other gets [UnfinishedInTheWay]. What is left then is a
  /// file that is not cellar's, or the temp of a write that has not ended,
  /// which holds no lock.
  Future<void> renameInto(
    MayChange change,
    String bodyPath,
    String path,
  ) async {
    for (var round = 1; ; round++) {
      final FileSystemException refused;
      final StackTrace trace;
      try {
        await change.os.renameOver(bodyPath, path);
        return;
      } on FileSystemException catch (error, stack) {
        refused = error;
        trace = stack;
      }
      if (!await _context.os.folderExists(path)) {
        Error.throwWithStackTrace(refused, trace);
      }
      final key = _paths.keyOfPath(path);
      final below = await _listing.objectBelow(key);
      if (below != null) throw KeyConflictError(key, conflictsWith: below);
      final stopped = await _leftovers.removeEmptyFolders(change, null, path);
      // Another write may make the folder again before the next rename, or put
      // its temp into it before the folder goes.
      if (stopped == null) {
        if (round < rounds) continue;
        Error.throwWithStackTrace(refused, trace);
      }
      if (!change.holdsEveryKey) throw const UnfinishedInTheWay();
      final refusal = stopped.refusal;
      if (refusal != null) {
        if (round < rounds) continue;
        Error.throwWithStackTrace(refusal, trace);
      }
      throw await _inTheWay(stopped.path);
    }
  }

  /// The failure of a commit for the file at [path], which stands in the way of
  /// its key while the lock files of all keys are held. Only a temp of a live
  /// instance proves a writer at work ([WriterAtWork]).
  Future<FileSystemException> _inTheWay(String path) async =>
      switch (await _leftovers.kindOf(path)) {
        Left.liveTemp => WriterAtWork(
          'Another write under this key is in progress. Another try, once it '
          'has ended, can succeed',
          path,
        ),
        Left.unknown => FileSystemException(
          'A file of another write stands in the way of the key, and it is not '
          'known whether that write has ended. Another try can succeed',
          path,
        ),
        Left.foreign => FileSystemException(
          'A file that is not an object stands in the way of the key',
          path,
        ),
      };
}

/// A commit found a file under its key's path that may be a step of another
/// key's commit, delete or move. It is made again under the lock files of all
/// keys, where no such step is seen.
final class UnfinishedInTheWay implements Exception {
  /// The signal, which no caller of the backend sees.
  const UnfinishedInTheWay();
}

/// The folder of a key was gone when a step needed it, and no object stands
/// above the key: the step failed with [error], and is made again with the
/// folder.
final class FolderTaken implements Exception {
  /// The failure of the step, for a caller whose rounds are used up.
  const FolderTaken(this.error, this.stack);

  /// What the step failed with.
  final FileSystemException error;

  /// Where the step failed.
  final StackTrace stack;
}
