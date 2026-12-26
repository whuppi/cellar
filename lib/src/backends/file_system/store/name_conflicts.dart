import 'dart:async';
import 'dart:io' show FileSystemException;

import 'package:cellar/src/backends/file_system/file_system_paths.dart'
    show parentOf;
import 'package:cellar/src/backends/file_system/os/store_lock.dart'
    show WriterAtWork;
import 'package:cellar/src/backends/file_system/store/commit_gate.dart';
import 'package:cellar/src/backends/file_system/store/leftover_sweep.dart';
import 'package:cellar/src/backends/file_system/store/object_listing.dart';
import 'package:cellar/src/backends/file_system/store/own_files.dart';
import 'package:cellar/src/backends/file_system/store/store_context.dart';
import 'package:cellar/src/backends/file_system/store/store_paths.dart';
import 'package:cellar/src/contract/errors.dart';

/// Finds what stands under a name a commit needs, where an object and a folder
/// of one name exclude each other: an object is a [KeyConflictError], empty
/// folders are taken out of the way, and work in progress of another key is
/// waited for.
final class NameConflicts {
  /// Made once by the backend, after the parts it works with.
  NameConflicts({
    required this._context,
    required this._leftovers,
    required this._listing,
    required this._ownFiles,
    required this._paths,
  });
  final StoreContext _context;
  final LeftoverSweep _leftovers;
  final ObjectListing _listing;
  final OwnFiles _ownFiles;
  final StorePaths _paths;

  /// How often a call makes the folder of its key again, or looks again at what
  /// stands at its key's path. Another call has to come between two steps each
  /// time for one more round.
  static const int rounds = 16;

  /// Throws when the metadata file of the new object at [path], a file that is
  /// there with no body beside it, is an object an earlier build stored: the
  /// two cannot both exist, and it is not the commit's to replace. One that no
  /// key reaches is replaced, since the caller could not take it out of the
  /// way.
  Future<void> refuseOlder(String path) async {
    final file = _paths.sidecarOf(path);
    final older = _paths.keyOfListedPath(file);
    if (older == null || await _ownFiles.whose(file) != FileOf.caller) return;
    throw KeyConflictError(_paths.keyOfPath(path), conflictsWith: older);
  }

  /// Throws [KeyConflictError] when an object stands above the key of [path].
  Future<void> refuseBelowObject(String path) async {
    final key = _paths.keyOfPath(path);
    final above = await _listing.objectAbove(key);
    if (above != null) throw KeyConflictError(key, conflictsWith: above);
  }

  /// Called with the [error] of a step that needs the folder of [path], which
  /// this call had made, before the commit point. A write of a key that is this
  /// folder's path, or of one above it, takes the folder away while it is empty.
  /// When that object is there now, this throws [KeyConflictError]; when nothing
  /// is there and the step failed for that, [FolderTaken]. For any other failure
  /// it returns, and the caller is told of it at once.
  ///
  /// An answer that has other meanings too counts only with the folder missing.
  /// One that says a name was absent counts with the folder there as well:
  /// another call can have made it again since, and Linux refuses names in a
  /// removed folder a moment before it drops the folder's own (`vfs_rmdir`).
  Future<void> refuseTaken(
    String path,
    FileSystemException error,
    StackTrace stack,
  ) async {
    final os = _context.os;
    final wasGone = os.isFolderGone(error);
    if (!wasGone && await os.folderExists(parentOf(path))) return;
    await refuseBelowObject(path);
    if (wasGone || os.mayBeFolderGoing(error)) throw FolderTaken(error, stack);
  }

  /// Runs [step], a rename onto the name [folder] for the object of [key]. When
  /// a folder has that name, the empty folders that deleted objects left there
  /// and what a crash left in them are removed, and the step goes once more.
  ///
  /// An object under the folder is a [KeyConflictError]; its key begins with
  /// [folderKey]. Any other file in it may be a step of another key's commit,
  /// delete or move, which holds that key's lock: a caller that holds the lock
  /// files of all keys sees none of those, and any other gets
  /// [UnfinishedInTheWay]. What is left then is a file that stays, or the temp of
  /// a write that has not ended, which holds no lock.
  Future<void> clearing(
    MayChange change,
    String folder,
    Future<void> Function() step, {
    required String folderKey,
    required String key,
  }) async {
    for (var round = 1; ; round++) {
      final FileSystemException refused;
      final StackTrace trace;
      try {
        return await step();
      } on FileSystemException catch (error, stack) {
        refused = error;
        trace = stack;
      }
      if (!await _context.os.folderExists(folder)) {
        Error.throwWithStackTrace(refused, trace);
      }
      final below = await _listing.objectBelow(folderKey);
      if (below != null) {
        // Metadata that is damaged passes for an object from the moment a
        // delete or a move has taken its body until it takes the file too.
        if (OwnFiles.mayBe(below) && !change.holdsEveryKey) {
          throw const UnfinishedInTheWay();
        }
        throw KeyConflictError(key, conflictsWith: below);
      }
      final stopped = await _leftovers.removeEmptyFolders(change, null, folder);
      // Another write may make the folder again before the next try, or put its
      // temp into it before the folder goes.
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
        Left.staying => FileSystemException(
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
