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

  /// Whether the file at [path] is cellar's own: a write temp, a tombstone, or
  /// a metadata file. A metadata file has its object beside it, or holds what
  /// cellar writes in one (its object is being written or deleted, or a crash
  /// left the file) and has no metadata file of its own.
  Future<bool> isOwn(String path) async {
    final name = nameOf(path);
    if (isTempName(name)) return true;
    if (!name.endsWith(sidecarSuffix)) return false;
    if (name.length == sidecarSuffix.length) return true;
    final body = path.substring(0, path.length - sidecarSuffix.length);
    if (await _context.os.fileExists(body)) return true;
    final bytes = await _pairs.readFileIfPresent(path);
    return bytes != null && await isLeftMetadata(path, bytes);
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
    if (!await isOwn(path)) return;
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
