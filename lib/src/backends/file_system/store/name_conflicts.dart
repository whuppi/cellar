import 'package:cellar/src/backends/file_system/store/commit_gate.dart';
import 'package:cellar/src/backends/file_system/store/leftover_sweep.dart';
import 'package:cellar/src/backends/file_system/store/object_listing.dart';
import 'package:cellar/src/backends/file_system/store/own_files.dart';
import 'package:cellar/src/backends/file_system/store/store_paths.dart';
import 'package:cellar/src/contract/errors.dart';

/// Finds what stands under a name a commit needs: an object is a
/// [KeyConflictError], and empty folders are taken out of the way.
final class NameConflicts {
  /// Made once by the backend, after the parts it works with.
  NameConflicts({
    required this._gate,
    required this._leftovers,
    required this._listing,
    required this._ownFiles,
    required this._paths,
  });
  final CommitGate _gate;
  final LeftoverSweep _leftovers;
  final ObjectListing _listing;
  final OwnFiles _ownFiles;
  final StorePaths _paths;

  /// Throws when the metadata file of the new object at [path], a file that is
  /// there with no body beside it, is an object an earlier build stored: the
  /// two cannot both exist, and it is not the commit's to replace. One that no
  /// key reaches is replaced, since the caller could not take it out of the
  /// way.
  Future<void> refuseOlder(String path) async {
    final file = _paths.sidecarOf(path);
    final older = _paths.keyOfListedPath(file);
    if (older == null || await _ownFiles.isOwn(file)) return;
    throw KeyConflictError(_paths.keyOfPath(path), conflictsWith: older);
  }

  /// Takes the empty folder [folder], which stands under a name the object of
  /// [key] needs, out of the way, and answers null, or the file that stopped
  /// it. An object under it is a conflict; its key begins with [folderKey].
  Future<String?> clearFolder(
    MayChange change,
    String folder, {
    required String folderKey,
    required String key,
  }) async {
    final below = await _listing.objectBelow(folderKey);
    if (below != null) throw KeyConflictError(key, conflictsWith: below);
    return _leftovers.removeEmptyFolders(
      change,
      null,
      folder,
      lockedStripe: _gate.stripeOf(key),
    );
  }
}
