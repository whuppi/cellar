import 'package:cellar/src/backends/file_system/file_system_paths.dart'
    show nameOf;
import 'package:cellar/src/backends/file_system/format/file_system_names.dart'
    as fsnames;
import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/store/store_context.dart';
import 'package:cellar/src/contract/errors.dart' show InvalidKeyError;
import 'package:cellar/src/rules/key_validation.dart' as keys;

/// The names of a store on its disk: where an object, its sidecar, a temp and
/// cellar's own folders lie, and which key a path belongs to. It touches no
/// disk.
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
  bool isWriteTemp(String path) =>
      path.contains(keys.writeTempSuffix) && _writeTempEnd.hasMatch(path);

  /// The folder of cellar's own files.
  String get reservedFolder => '${_context.baseDir}/${keys.reservedFolderName}';

  /// The lock file of the stripe [stripe].
  String stripePath(int stripe) =>
      '$reservedFolder/locks/${stripe.toRadixString(16)}';

  /// The file of the commit counter.
  String get clockPath => '$reservedFolder/$clockName';

  /// The name of the commit counter's file in the reserved folder.
  static const String clockName = 'clock';

  /// The path of [key].
  String file(String key) => pathOfNames(fsnames.pathOf(key));

  /// The path of [key] for a call that would create it: a key with a name of
  /// cellar's own files is refused.
  String newFile(String key) {
    keys.validateNewBackendKey(key);
    return file(key);
  }

  /// The name of a handle's own file for [key], see [fsnames.handleNameOf].
  String handleNameOf(String key) => fsnames.handleNameOf(key);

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

  /// The key an earlier build's write of the temp at [path] was for, or null
  /// when the name gives none. That build put the marker after the name of the
  /// object's file, which was the last segment of the key as it is; the folders
  /// may have their new names by now.
  String? keyOfOlderTemp(String path) {
    final names = path.substring(_context.baseDir.length + 1).split('/');
    final at = names.last.lastIndexOf(keys.writeTempSuffix);
    if (at < 1) return null;
    final segment = names.removeLast().substring(0, at);
    final folder = names.isEmpty ? '' : fsnames.keyOf(names);
    if (folder == null) return null;
    final key = folder.isEmpty ? segment : '$folder/$segment';
    try {
      keys.validateKey(key);
      return key;
    } on InvalidKeyError {
      return null;
    }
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
  /// owns the file. An object an earlier build stored under a sidecar's name is
  /// taken for the sidecar: `OwnFiles` tells the two apart.
  String? keyOfFileName(String name, List<String> dirNames) {
    var body = name;
    if (body.endsWith(keys.sidecarSuffix)) {
      body = body.substring(0, body.length - keys.sidecarSuffix.length);
    } else if (keys.isTempName(name)) {
      for (final marker in [keys.writeTempSuffix, keys.tombstoneSuffix]) {
        final at = body.lastIndexOf(marker);
        if (at >= 0) {
          body = body.substring(0, at);
          break;
        }
      }
    }
    if (body.isEmpty) return null;
    return fsnames.keyOf([...dirNames, body]);
  }

  /// The key of the object whose body is the file [name] of the folder
  /// [dirNames], or null when no key gives those names.
  String? keyOfBody(String name, List<String> dirNames) =>
      fsnames.keyOf([...dirNames, name]);

  /// Whether [path], an entry of the bucket's root folder, is the folder of
  /// cellar's own files.
  bool isReservedName(String path) => nameOf(path) == keys.reservedFolderName;

  /// The name of the owners folder in the reserved folder.
  static const String ownersFolderName = 'owners';

  /// The folder of the owner files.
  String get ownersFolder => '$reservedFolder/$ownersFolderName';

  static const String _handlesFolderName = 'handles';

  /// The folder of every instance's handles.
  String get handlesFolder => '$reservedFolder/$_handlesFolderName';

  /// The name of the volumes folder in the reserved folder.
  static const String volumesFolderName = 'volumes';
  static const String _trashFolderName = 'trash';
  static const String _stagingFolderName = 'staging';

  static final RegExp _volumeWrapperName = RegExp(r'^\.v[0-9a-f]{16}$');

  /// Whether [name] is the name of a volume's folder: `.v` and 16 lower-case
  /// hex digits. A key's name never starts with a dot, so no key's folder is
  /// one. The name alone makes no volume, see [volumeMarkerOf].
  static bool isVolumeWrapperName(String name) =>
      _volumeWrapperName.hasMatch(name);

  /// The file that makes [wrapper] a volume. Its presence is the whole test:
  /// cellar writes it last, beside the engine's folder, where nothing an engine
  /// makes by its own path can lie.
  static String volumeMarkerOf(String wrapper) => '$wrapper/made';

  /// The folder of the engine inside [wrapper].
  static String volumeDataOf(String wrapper) => '$wrapper/data';

  /// The folder of the bucket's volumes.
  String get volumesFolder => '$reservedFolder/$volumesFolderName';

  /// Where a delete moves a volume's incarnation, and a prefix delete an object
  /// folder, in one rename before it removes it, and where the sweep at open
  /// removes what a crash left.
  String get trashFolder => '$reservedFolder/$_trashFolderName';

  /// Where a copy fills the new incarnation before it is renamed into place,
  /// and where the sweep at open removes what a crash left.
  String get stagingFolder => '$reservedFolder/$_stagingFolderName';
}
