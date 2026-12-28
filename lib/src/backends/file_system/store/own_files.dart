import 'package:cellar/src/backends/file_system/file_system_paths.dart'
    show nameOf;
import 'package:cellar/src/backends/file_system/format/file_system_ladder.dart'
    show isCellarOwnedSidecar;
import 'package:cellar/src/backends/file_system/store/commit_gate.dart';
import 'package:cellar/src/backends/file_system/store/object_pairs.dart';
import 'package:cellar/src/backends/file_system/store/store_context.dart';
import 'package:cellar/src/backends/file_system/store/store_paths.dart';
import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/rules/reserved_key_names.dart';

/// Tells cellar's own files beside the objects from the objects an earlier
/// build stored under names of the same shape. That build refused no such key,
/// so `a.meta.json` can be an object, or the metadata of the object `a`.
final class OwnFiles {
  /// Made once by the backend, after the parts it works with.
  OwnFiles({
    required this._context,
    required this._gate,
    required this._pairs,
    required this._paths,
  });
  final StoreContext _context;
  final CommitGate _gate;
  final ObjectPairs _pairs;
  final StorePaths _paths;

  /// Whether the file of [key] can be one of cellar's own, by its name. Every
  /// other key is an object's, and costs no look at the disk.
  static bool mayBe(String key) =>
      fileSystemOwnedSegmentRefusal(key.substring(key.lastIndexOf('/') + 1)) !=
      null;

  /// Whose the file at [path] is. Cellar's own are a write temp, a tombstone,
  /// and a metadata file: one that has its object beside it, or that holds what
  /// cellar writes in one (its object is being written or deleted, or a crash
  /// left the file) and has no metadata file of its own.
  ///
  /// A caller may hold no lock, so another call can take the file away between
  /// two looks. That is [FileOf.nobody], never an object.
  Future<FileOf> whose(String path) async {
    final name = nameOf(path);
    if (isTempName(name)) return FileOf.cellar;
    if (!name.endsWith(sidecarSuffix)) return FileOf.caller;
    if (name.length == sidecarSuffix.length) return FileOf.cellar;
    final body = path.substring(0, path.length - sidecarSuffix.length);
    if (await _context.os.fileExists(body)) return FileOf.cellar;
    // An object's metadata file is the last of the two that a delete or a move
    // takes away. Looked for after the object, it could be gone by then, and
    // the object would pass for a metadata file.
    if (await _context.os.fileExists('$path$sidecarSuffix')) {
      return await _context.os.fileExists(path) ? FileOf.caller : FileOf.nobody;
    }
    final bytes = await _pairs.readFileIfPresent(path);
    if (bytes == null) return FileOf.nobody;
    return isCellarOwnedSidecar(bytes) ? FileOf.cellar : FileOf.caller;
  }

  /// Whether [bytes], the content of the metadata file at [path] with no object
  /// beside it, are what cellar writes in one, and the file has no metadata
  /// file of its own, which only an object has.
  Future<bool> isLeftMetadata(String path, List<int> bytes) async =>
      isCellarOwnedSidecar(bytes) &&
      !await _context.os.fileExists('$path$sidecarSuffix');

  /// Throws [InvalidKeyError] when the file of [key] is one of cellar's own. A
  /// key with no file has no object, like any other.
  Future<void> refuse(String key) async {
    if (!mayBe(key)) return;
    final path = _paths.file(key);
    if (await whose(path) != FileOf.cellar) return;
    if (!key.endsWith(sidecarSuffix) && !await _context.os.fileExists(path)) {
      return;
    }
    throw InvalidKeyError(
      key,
      key.endsWith(sidecarSuffix)
          ? 'the file of this name holds the content type and metadata of the '
                'object "${_bodyKeyOf(key)}"'
          : 'the file of this name is one cellar fills or leaves behind while '
                'it writes or deletes an object',
    );
  }

  static String _bodyKeyOf(String key) =>
      key.substring(0, key.length - sidecarSuffix.length);

  /// The stripes a change of the object at [key] holds: its own, and for a key
  /// that names the metadata file of another key, the one of that key too, so
  /// no commit of it makes the file cellar's own meanwhile.
  Set<int> stripesOf(String key) => {
    _gate.stripeOf(key),
    if (key.endsWith(sidecarSuffix) && key.length > sidecarSuffix.length)
      _gate.stripeOf(_bodyKeyOf(key)),
  };
}

/// Whose a file is that has the name of one of cellar's own.
enum FileOf {
  /// Cellar's own, no object.
  cellar,

  /// An object of the caller's.
  caller,

  /// There is no such file any more: it went after the caller saw its name.
  nobody,
}
