import 'package:cellar/src/backends/file_system/file_system_paths.dart'
    show nameOf;
import 'package:cellar/src/backends/file_system/format/file_system_names.dart'
    as fsnames;
import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/store/store_context.dart';
import 'package:cellar/src/rules/key_validation.dart' as keys;

/// The names of a store on its disk: where an object, its sidecar, a temp and
/// cellar's own folders lie, and which key a path belongs to. It touches no disk.
final class StorePaths {
  /// Made once by the backend, after the parts it works with.
  StorePaths({required this._context});
  final StoreContext _context;

  /// The names a write temp takes after the marker: the owner's 16 and a nonce
  /// of 16, or the first build's 16 alone. A file with the marker and any other
  /// ending is not one, and may be a caller's object.
  static final RegExp _writeTempEnd = RegExp(
    '${RegExp.escape(keys.writeTempSuffix)}(?:[0-9a-f]{16}|[0-9a-f]{32})\$',
  );

  /// Whether [path] is a write temp of cellar's.
  bool isWriteTemp(String path) => _writeTempEnd.hasMatch(path);

  /// The folder of cellar's own files.
  String get reservedFolder => '${_context.baseDir}/${keys.reservedFolderName}';

  /// The lock file of the stripe [stripe].
  String stripePath(int stripe) =>
      '$reservedFolder/locks/${stripe.toRadixString(16)}';

  /// The file of the commit counter.
  String get clockPath => '$reservedFolder/$clockName';

  /// The name of the commit counter's file in the reserved folder.
  static const String clockName = 'clock';

  /// The path of [key]. Every operation that takes a key reaches its file here,
  /// so the key check runs once for all of them.
  String file(String key) {
    keys.validateBackendKey(key);
    return pathOfNames(fsnames.pathOf(key));
  }

  /// The path under the bucket of the names [names] (a folder chain, then the
  /// object's own file).
  String pathOfNames(List<String> names) =>
      [_context.baseDir, ...names].join('/');

  /// The folder of the names [names], with its trailing separator, the form a
  /// walk and a subtree delete name a folder by.
  String folderOfNames(List<String> names) => '${pathOfNames(names)}/';

  /// The sidecar of the body at [path].
  String sidecarOf(String path) => '$path${keys.sidecarSuffix}';

  /// The key of the file at [path], a path made by [file].
  String keyOfPath(String path) {
    final key = keyOfListedPath(path);
    if (key == null) throw StateError('no key is named by the path $path');
    return key;
  }

  /// The key of the path [path] under the bucket, or null when its names are no
  /// key (a stranger's, or a name a listing found). A caller that passes a path
  /// made by [file] uses [keyOfPath] instead.
  String? keyOfListedPath(String path) {
    final below = path.substring(_context.baseDir.length + 1);
    return fsnames.keyOf(below.split('/'));
  }

  /// The key of the write temp at [path], or null when the path is not one
  /// under this bucket.
  String? keyOfWriteTemp(String path) {
    final match = _writeTempEnd.firstMatch(path);
    if (match == null) return null;
    final before = path.substring(0, match.start);
    if (!before.startsWith('${_context.baseDir}/') || before.endsWith('/')) {
      return null;
    }
    return keyOfListedPath(before);
  }

  /// Whether the entry of the top folder is a key's name or a split piece, the
  /// entries an empty prefix clears. A stranger's name is left alone.
  bool isKeyName(FolderEntry entry) {
    final name = nameOf(entry.path);
    if (entry.isFile) return keyOfFileName(name, const []) != null;
    return fsnames.isSplitPiece(name) || fsnames.segmentOf([name]) != null;
  }

  /// The key a file of the folder [dirNames] belongs to, from its own name. A
  /// sidecar, a write temp and a tombstone belong to the key of their body, so
  /// their marker comes off the name before it is decoded. Null when no key
  /// owns the file.
  String? keyOfFileName(String name, List<String> dirNames) {
    var body = name;
    if (body.endsWith(keys.sidecarSuffix)) {
      body = body.substring(0, body.length - keys.sidecarSuffix.length);
    } else {
      for (final marker in [keys.writeTempSuffix, keys.tombstoneSuffix]) {
        final at = body.indexOf(marker);
        if (at >= 0) {
          body = body.substring(0, at);
          break;
        }
      }
    }
    if (body.isEmpty) return null;
    return fsnames.keyOf([...dirNames, body]);
  }

  // ── Internal: key listing (excludes .meta.json sidecars + tombstones) ──

  /// Platform path → key form. Directory.list returns `\`-separated
  /// paths on Windows; keys are always `/`-separated (the grammar forbids
  /// `\`), so both prefix filtering and key reconstruction compare in
  /// key form.

  /// Whether [path], an entry of the bucket's root folder, is the folder of
  /// cellar's own files.
  bool isReservedName(String path) => nameOf(path) == keys.reservedFolderName;

  /// Whether [path] is an object's body: no sidecar, tombstone or write temp.
  bool isUserFile(String path) {
    if (path.endsWith(keys.sidecarSuffix)) return false;
    if (path.contains(keys.tombstoneSuffix)) return false;
    if (path.contains(keys.writeTempSuffix)) return false;
    return true;
  }

  // ── Handles ──
  //
  // ── Owners ──
  //
  // Every instance has an owner: its id, 16 lower-case hex characters, which
  // names each write temp, staging folder and handle folder it leaves (so each
  // such name carries its owner). The owner's file is `.cellar/owners/<id>`:
  // the instance creates it and takes its lock at its first operation that
  // leaves anything behind, and holds the lock for life; `dispose` removes the
  // file and gives the lock up. A sweep asks the owner's lock without waiting:
  // a lock that is taken means the owner lives, and its leftovers stay however
  // old they look; a free lock means the owner is gone, so its file goes and
  // its leftovers go with it. Where the system has no file locks an owner
  // cannot be told from a gone one, so no sweep of another instance removes
  // its leftovers: the opening step removes them, and no sweep reads an age.
  // The first commit on such a system gives the notice that says so.

  /// The name of the owners folder in the reserved folder.
  static const String ownersFolderName = 'owners';

  /// The folder of the owner files.
  String get ownersFolder => '$reservedFolder/$ownersFolderName';

  // `handles/<owner>/<n>/<name>`, under the reserved folder: one folder per
  // backend object, one per handle, so a handle never names another's file.
  // The folder of an instance is named by its owner and is removed by a sweep
  // of another instance only when that owner is gone.

  static const String _handlesFolderName = 'handles';

  /// The folder of every instance's handles.
  String get handlesFolder => '$reservedFolder/$_handlesFolderName';

  /// The name of the volumes folder in the reserved folder.
  static const String volumesFolderName = 'volumes';
  static const String _trashFolderName = 'trash';
  static const String _stagingFolderName = 'staging';

  /// The folder of the bucket's volumes.
  String get volumesFolder => '$reservedFolder/$volumesFolderName';

  /// Where a delete moves an incarnation, in one rename, before it removes
  /// it, and where the sweep at open removes what a crash left.
  String get trashFolder => '$reservedFolder/$_trashFolderName';

  /// Where a copy fills the new incarnation before it is renamed into place,
  /// and where the sweep at open removes what a crash left.
  String get stagingFolder => '$reservedFolder/$_stagingFolderName';
}
