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

/// One object the model holds. [unreadable] is the name of the error a read, a
/// copy or a move from the object throws, when a known defect left an object the
/// release cannot read (null for every readable object).
final class ModelObject {
  const ModelObject(
    this.bytes,
    this.contentType,
    this.metadata, {
    this.unreadable,
  });

  final Uint8List bytes;
  final String? contentType;
  final Map<String, String> metadata;
  final String? unreadable;
}

/// The expected state of a store after a run's ops.
///
/// The rules, each from the contract in `lib/src/contract/storage_backend.dart`
/// and its conformance suite in `lib/src/testing/storage_backend/storage_backend_conformance.dart`:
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
///   1912 of `file_system_backend_io.dart`). The runs check the other
///   backends against this reading.
/// A way a release's real code breaks the contract. A run that uses a defect
/// table makes the model follow the defect for each op that meets it, so the
/// model stays in step with the disk the release left; the defect is reported,
/// never hidden. Today's code has no table: it follows the contract.
abstract interface class ModelDefect {
  /// The id the run reports, for example `D1`.
  String get id;

  /// What the defect does, in one line.
  String get summary;

  /// The release line that causes it.
  String get cause;

  /// The conformance line it breaks.
  String get breaks;

  /// How today's code treats the case: `follows the contract`, or `shows what
  /// 1.0.0 showed` with the reason the disk cannot tell the result from a valid
  /// state.
  String get today;

  /// Whether [op], run on [state], meets this defect.
  bool matches(ModelStore state, Op op);

  /// The answer the release gives for a matching op, with the change it leaves on
  /// [state] applied to [state].
  Answer apply(ModelStore state, Op op);
}

final class ModelStore {
  /// A model that follows [defects] for the ops that meet them.
  ModelStore({this.defects = const [], this.existingKeyOverwrites = false});

  /// A model with the same objects and folders as [from], following [defects]
  /// (none by default): how a build that follows the contract continues a store
  /// another build left.
  ModelStore.continuing(
    ModelStore from, {
    this.defects = const [],
    this.existingKeyOverwrites = false,
  }) {
    // A continuing build reads the bytes the release left, so no object keeps
    // the release's unreadable mark.
    for (final entry in from._objects.entries) {
      final object = entry.value;
      _objects[entry.key] = ModelObject(
        object.bytes,
        object.contentType,
        object.metadata,
      );
    }
    _folders.addAll(from._folders);
  }

  /// The defects this model follows, in order.
  final List<ModelDefect> defects;

  /// Whether a write, copy or move onto a key that is an object already is
  /// never refused by the key rule, as the IndexedDB store places an existing
  /// key. A store holds such a pair only when an older layout wrote it, and no
  /// pair is made new. The native stacks refuse it, so the switch is on for the
  /// web stacks alone.
  final bool existingKeyOverwrites;
  final Map<String, ModelObject> _objects = {};

  /// The folders the store holds on disk: every ancestor of a key that was
  /// written, copied or moved into, and never removed by a delete.
  final Set<String> _folders = {};

  /// Whether [key] is an object.
  bool hasObject(String key) => _objects.containsKey(key);

  /// Whether the object at [key] has a sidecar on disk: a content type or
  /// metadata. A 1.0.0 write without either leaves no sidecar.
  bool hasSidecar(String key) {
    final object = _objects[key];
    return object != null &&
        (object.contentType != null || object.metadata.isNotEmpty);
  }

  /// Places the object at [from] at [to] and keeps [to]'s own content type and
  /// metadata, as a release does when the source has no sidecar. A [move] removes
  /// [from].
  void placeKeepingDestinationFacts(
    String from,
    String to, {
    required bool move,
  }) {
    final source = _objects[from]!;
    final destination = _objects[to]!;
    if (move) _objects.remove(from);
    _objects[to] = ModelObject(
      source.bytes,
      destination.contentType,
      Map.of(destination.metadata),
    );
  }

  /// Whether [key] is a folder with no object under it: a folder left by
  /// deletes.
  bool isBareFolder(String key) =>
      _folders.contains(key) &&
      !_objects.containsKey(key) &&
      !_objects.keys.any((object) => object.startsWith('$key/'));

  /// The keys the model holds, sorted.
  List<String> get keys => _objects.keys.toList()..sort();

  /// The object at [key], or null.
  ModelObject? object(String key) => _objects[key];

  /// Stores [object] at [key] with no contract check. A known defect uses it for an
  /// op the release accepted and the contract refuses, to leave the release's state.
  void putAccepted(String key, ModelObject object) => _objects[key] = object;

  /// Removes the object at [key] with no contract check, as [putAccepted] stores.
  void removeAccepted(String key) => _objects.remove(key);

  /// The answer of [op], and its effect on the model.
  Answer apply(Op op) {
    for (final defect in defects) {
      if (defect.matches(this, op)) return defect.apply(this, op);
    }
    return applyContract(op);
  }

  /// The answer of [op] under the contract alone. A defect that accepts an op the
  /// contract accepts too calls it, then changes what the release left.
  Answer applyContract(Op op) {
    try {
      return _apply(op);
    } on ModelError catch (error) {
      return Answer('error ${error.name}');
    }
  }

  /// Whether a write, copy or move to [key] is refused by the key-shape rule.
  bool conflicts(String key) {
    for (final existing in _objects.keys) {
      if (existing == key) continue;
      if (key.startsWith('$existing/') || existing.startsWith('$key/')) {
        return true;
      }
    }
    return false;
  }

  /// Whether the object at [key] is one a read of it fails on, and the error's
  /// name.
  String? unreadableError(String key) => _objects[key]?.unreadable;

  /// Marks the object at [key] as unreadable with the error [name]. A defect
  /// leaves the object's bytes and facts as the release holds them.
  void markUnreadable(String key, String name) {
    final object = _objects[key]!;
    _objects[key] = ModelObject(
      object.bytes,
      object.contentType,
      object.metadata,
      unreadable: name,
    );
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
        _addFoldersOf(key);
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
        _addFoldersOf(key);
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
        _addFoldersOf(to);
        _checkFree(to);
        _objects[to] = ModelObject(
          source.bytes,
          source.contentType,
          Map.of(source.metadata),
        );
        return const Answer('ok');
      case MoveOp(:final from, :final to):
        final source = _need(from);
        _addFoldersOf(to);
        _checkFree(to);
        _objects.remove(from);
        _objects[to] = source;
        return const Answer('ok');
      case ReplaceMetadataOp(:final key, :final contentType, :final metadata):
        if (contentType != null || metadata.isNotEmpty) _addFoldersOf(key);
        final object = _need(key);
        _objects[key] = ModelObject(
          object.bytes,
          contentType,
          Map.of(metadata),
          unreadable: object.unreadable,
        );
        return const Answer('ok');
      case ListKeysOp(:final prefix):
        final listed = keys.where((key) => key.startsWith(prefix)).toList();
        return Answer('keys ${listed.join(',')}');
    }
  }

  /// Leaves on the store the folders a write to [key] would make, as a release
  /// does when a defect makes it create them before it fails.
  void leaveFoldersOf(String key) => _addFoldersOf(key);

  /// Records the folders a write to [key] makes: every ancestor, unless one of
  /// them is an object, where the file system refuses the folder.
  void _addFoldersOf(String key) {
    final ancestors = <String>[];
    var cut = key.lastIndexOf('/');
    while (cut > 0) {
      ancestors.add(key.substring(0, cut));
      cut = key.lastIndexOf('/', cut - 1);
    }
    if (ancestors.any(_objects.containsKey)) return;
    _folders.addAll(ancestors);
  }

  ModelObject _need(String key) {
    final object = _objects[key];
    if (object == null) throw const ModelError('ObjectNotFoundError');
    return object;
  }

  /// Refuses a key that lies below an object or is the folder of objects. The
  /// key itself is not a conflict: an overwrite is never one.
  void _checkFree(String key) {
    if (existingKeyOverwrites && _objects.containsKey(key)) return;
    if (conflicts(key)) throw const ModelError('KeyConflictError');
  }
}
