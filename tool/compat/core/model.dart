/// The expected truth of a run: the storage contract applied to plain maps. No
/// backend is consulted, so a divergence is the backend's fault or the
/// contract's, never the model's bookkeeping.
library;

import 'dart:typed_data';

import 'ops.dart';
import 'text.dart';

/// An error the contract names, by its class name. Thrown inside [ModelStore]
/// and answered as text.
final class ModelError implements Exception {
  const ModelError(this.name);

  /// The class name the backend's error has at runtime.
  final String name;
}

/// One object the model holds.
final class ModelObject {
  const ModelObject(this.bytes, this.contentType, this.metadata);

  final Uint8List bytes;
  final String? contentType;
  final Map<String, String> metadata;
}

/// The expected state of a store after a run's ops.
///
/// The rules, each from the contract in `lib/src/core/storage_backend.dart`
/// and its conformance suite in `lib/src/testing/storage_backend_conformance.dart`:
/// - a read of a missing key throws `ObjectNotFoundError` (the read is
///   declared at line 137); a head of a missing key answers null (line 155,
///   answered here as `absent`);
/// - a delete of a missing key is a silent success (line 166);
/// - a write, a stream write, or a copy into a key that is below an object or is
///   the folder of objects throws `KeyConflictError` and changes nothing (lines
///   114 to 117; the conformance group 'a key is never both an object and a
///   folder of objects', lines 1064 to 1162); an overwrite is never a conflict
///   (line 1153);
/// - a move follows the same rule, and the source counts: a destination below
///   the source, or the folder of the source, is a `KeyConflictError` and the
///   source stays whole (the mover group, lines 904 to 988);
/// - a copy of a missing source, and a move of a missing source, throw
///   `ObjectNotFoundError` and change nothing (lines 245 to 249 and 333 of
///   `test/batteries/broken_fakes_battery.dart`, which name the correct
///   behaviour a broken fake breaks);
/// - a copy and a move carry the content type and the metadata (lines 232 to
///   236 and the mover group, lines 795 to 803);
/// - a replaceMetadata of a missing key throws `ObjectNotFoundError`. The
///   contract is silent on it without `ifMatch` (lines 255 to 256 cover only
///   the `ifMatch` case); the file-system backend throws it (lines 1893 and
///   1912 of `file_system_backend_native.dart`). The runs check the other
///   backends against this reading.
final class ModelStore {
  final Map<String, ModelObject> _objects = {};

  /// The keys the model holds, sorted.
  List<String> get keys => _objects.keys.toList()..sort();

  /// The object at [key], or null.
  ModelObject? object(String key) => _objects[key];

  /// The answer of [op], and its effect on the model.
  Answer apply(Op op) {
    try {
      return _apply(op);
    } on ModelError catch (error) {
      return Answer('error ${error.name}');
    }
  }

  Answer _apply(Op op) {
    switch (op) {
      case WriteOp(
        :final key,
        :final size,
        :final salt,
        :final contentType,
        :final metadata,
      ):
        _checkFree(key);
        _objects[key] = ModelObject(
          bodyOf(size, salt),
          contentType,
          Map.of(metadata),
        );
        return const Answer('ok');
      case WriteStreamOp(
        :final key,
        :final size,
        :final salt,
        :final contentType,
        :final metadata,
      ):
        _checkFree(key);
        _objects[key] = ModelObject(
          bodyOf(size, salt),
          contentType,
          Map.of(metadata),
        );
        return const Answer('ok');
      case ReadOp(:final key):
        final bytes = _need(key).bytes;
        return Answer(bytesText(bytes), bytes);
      case HeadOp(:final key):
        final object = _objects[key];
        if (object == null) return const Answer('absent');
        return Answer(
          'info ${infoText(size: object.bytes.length, contentType: object.contentType, metadata: object.metadata)}',
        );
      case DeleteOp(:final key):
        _objects.remove(key);
        return const Answer('ok');
      case CopyOp(:final from, :final to):
        final source = _need(from);
        _checkFree(to);
        _objects[to] = ModelObject(
          source.bytes,
          source.contentType,
          Map.of(source.metadata),
        );
        return const Answer('ok');
      case MoveOp(:final from, :final to):
        final source = _need(from);
        _checkFree(to);
        _objects.remove(from);
        _objects[to] = source;
        return const Answer('ok');
      case ReplaceMetadataOp(:final key, :final contentType, :final metadata):
        final object = _need(key);
        _objects[key] = ModelObject(
          object.bytes,
          contentType,
          Map.of(metadata),
        );
        return const Answer('ok');
      case ListKeysOp(:final prefix):
        final listed = keys.where((key) => key.startsWith(prefix)).toList();
        return Answer('keys ${listed.join(',')}');
    }
  }

  ModelObject _need(String key) {
    final object = _objects[key];
    if (object == null) throw const ModelError('ObjectNotFoundError');
    return object;
  }

  /// Refuses a key that lies below an object or is the folder of objects. The
  /// key itself is not a conflict: an overwrite is never one.
  void _checkFree(String key) {
    for (final existing in _objects.keys) {
      if (existing == key) continue;
      if (key.startsWith('$existing/') || existing.startsWith('$key/')) {
        throw const ModelError('KeyConflictError');
      }
    }
  }
}
