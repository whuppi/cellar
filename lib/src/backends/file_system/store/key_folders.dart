import 'dart:async';
import 'dart:io' show FileSystemException;

import 'package:cellar/src/backends/file_system/file_system_paths.dart'
    show parentOf;
import 'package:cellar/src/backends/file_system/store/commit_gate.dart';
import 'package:cellar/src/backends/file_system/store/name_conflicts.dart';
import 'package:cellar/src/backends/file_system/store/owners.dart';
import 'package:cellar/src/backends/file_system/store/store_context.dart';
import 'package:cellar/src/backends/file_system/store/store_flush.dart';
import 'package:cellar/src/backends/file_system/store/store_opening.dart';

/// Makes the folders that a key's files go into, which a write of a key that is
/// one of these folders' paths can take away while they are empty.
final class KeyFolders {
  /// Made once by the commit that uses it.
  KeyFolders({
    required this._context,
    required this._conflicts,
    required this._flusher,
    required this._gate,
    required this._opening,
    required this._owners,
  });
  final StoreContext _context;
  final NameConflicts _conflicts;
  final StoreFlush _flusher;
  final CommitGate _gate;
  final StoreOpening _opening;
  final Owners _owners;

  /// Creates the folder of [path], and answers whether this call made the
  /// bucket itself: then the store this instance knew is gone, see
  /// [StoreOpening.forget].
  Future<bool> create(String path, {MayChange? held}) async {
    final os = _context.os;
    final change = held ?? await _gate.mayFill();
    try {
      final created = await change.os.createFolder(parentOf(path));
      return created.contains(_context.baseDir);
    } on FileSystemException catch (error, stack) {
      // A path the system refuses as too long goes up unchanged to the one
      // mapping place in `FailureMapping.write`.
      if (os.isPathTooLong(error)) Error.throwWithStackTrace(error, stack);
      if (os.mayBeFolderGoing(error)) {
        if (!await _isNameRefused(change, parentOf(path))) {
          throw FolderTaken(error, stack);
        }
        // An object that took a folder's place refuses the name as well.
        await _conflicts.refuseBelowObject(path);
      } else {
        // A name on the way is an object, or a folder on the way went between
        // two steps of making the chain.
        await _conflicts.refuseTaken(path, error, stack);
      }
      Error.throwWithStackTrace(error, stack);
    }
  }

  /// Whether the system refuses a name on the way to [folder]. A folder that
  /// could not be made is missing either way, so each one is made once more, by
  /// itself: a name is refused when the folder it goes into is there.
  Future<bool> _isNameRefused(MayChange change, String folder) async {
    for (final level in _flusher.chainOf(folder).reversed) {
      try {
        final created = await change.os.createFolder(level);
        if (created.contains(_context.baseDir)) {
          _opening.forget();
          await _owners.forget();
        }
      } on FileSystemException {
        return _context.os.folderExists(parentOf(level));
      }
    }
    return false;
  }
}
