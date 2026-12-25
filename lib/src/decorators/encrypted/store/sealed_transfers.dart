import 'dart:async';

import 'package:cellar/src/contract/capabilities/object_mover.dart';
import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/contract/object_info.dart';
import 'package:cellar/src/contract/storage_backend.dart';
import 'package:cellar/src/contract/write_options.dart';
import 'package:cellar/src/decorators/encrypted/sealed/seal_grant.dart';
import 'package:cellar/src/decorators/encrypted/store/encrypted_reads.dart';
import 'package:cellar/src/decorators/encrypted/store/encrypted_names.dart'
    show laterNamesOf;
import 'package:cellar/src/decorators/encrypted/store/seal_sessions.dart';
import 'package:cellar/src/decorators/encrypted/store/sealed_objects.dart';
import 'package:cellar/src/decorators/encrypted/store/seen_info.dart';
import 'package:cellar/src/rules/reserved_metadata.dart';

/// The source changed while it was copied or moved. Never leaves the layer.
final class _SourceMoved implements Exception {
  const _SourceMoved();
}

/// Copies and moves objects between places, and changes their metadata, for a
/// caller that holds the keys involved.
///
/// A record holds one grant, for its own place. A sealed body is never opened
/// here: its data key is sealed again for the new place, and the stored bytes go
/// as they are. An object of the older format is sealed by any change of it, so
/// nothing writes a record of that format.
final class SealedTransfers {
  /// Made once by the backend, after the parts it works with.
  SealedTransfers({
    required this._inner,
    required this._sealed,
    required this._seen,
    required this._reads,
  });

  final StorageBackend _inner;
  final SealedObjects _sealed;
  final SeenInfo _seen;
  final EncryptedReads _reads;

  /// How many times a transfer starts over when its source changes under it.
  static const int _attempts = 3;

  Future<ObjectInfo> _sourceOf(String key) async {
    final info =
        await _seen.head(key, proven: true) ?? (throw ObjectNotFoundError(key));
    if (!_seen.isSealed(info)) _seen.refuseUnreadable(info);
    return info;
  }

  /// [once] on the source's record, again while the source changes under it.
  Future<T> _startingOver<T>(
    String sourceKey,
    String destKey,
    Future<T> Function(ObjectInfo info) once,
  ) async {
    for (var attempt = 1; attempt <= _attempts; attempt++) {
      try {
        return await once(await _sourceOf(sourceKey));
      } on _SourceMoved {
        continue;
      }
    }
    throw WriteError(
      destKey,
      cause: 'the source kept changing while it was copied',
    );
  }

  /// Copies [sourceKey] to [destKey]. An encrypted object stays encrypted.
  Future<void> copy(String sourceKey, String destKey) =>
      _startingOver(sourceKey, destKey, (info) async {
        if (_isPlain(info)) {
          await _settle(info);
          return _copyPlain(sourceKey, destKey);
        }
        await _carry(info, destKey, agedFrom: null, moves: false);
      });

  /// Moves [sourceKey] to [destKey] with [inner], the inner backend's mover,
  /// or null where it has none. The object keeps its age: one that is written
  /// again gets the stamp [ageToKeep] answers.
  Future<void> move(
    String sourceKey,
    String destKey,
    ObjectMover? inner,
    DateTime? Function(ObjectInfo source) ageToKeep,
  ) => _startingOver(sourceKey, destKey, (info) async {
    if (_isPlain(info) && inner != null) {
      await _settle(info);
      if (inner is! MetadataRewritingMover) {
        return inner.move(sourceKey, destKey);
      }
      // Another writer may have put a sealed object at the source since its
      // record was read: its grant opens at that place alone. The record the
      // store moves decides, not the one read before.
      return inner.moveRewritingMetadata(sourceKey, destKey, (metadata) {
        if (_hasSeal(metadata)) throw const _SourceMoved();
        return metadata;
      });
    }
    if (_seen.isSealed(info) && inner is MetadataRewritingMover) {
      return _moveSealed(info, destKey, inner);
    }
    if (_isPlain(info)) {
      await _settle(info);
      await _copyPlain(sourceKey, destKey);
    } else {
      await _carry(info, destKey, agedFrom: ageToKeep(info), moves: true);
    }
    // The source goes only while it is the version that was carried: a write
    // that landed on it meanwhile is kept, and the move ends with the conflict.
    await _inner.delete(
      sourceKey,
      ifMatch: _inner.capabilities.conditions ? info.etag : null,
    );
  });

  /// Whether a record holds a name that the encryption layer alone writes.
  static bool _hasSeal(Map<String, String> metadata) => metadata.keys.any(
    (name) => isEncryptionFamilyName(name) && !isEncryptionHintName(name),
  );

  /// The inner copy of a plain object. A sealed one that replaced it since its
  /// record was read arrives with the grant of its old place, which nobody
  /// can open: it is deleted again, and the copy starts over.
  Future<void> _copyPlain(String sourceKey, String destKey) async {
    await _inner.copy(sourceKey, destKey);
    final copied = await _inner.head(destKey);
    if (copied == null || !_hasSeal(copied.metadata)) return;
    await _inner.delete(
      destKey,
      ifMatch: _inner.capabilities.conditions ? copied.etag : null,
    );
    throw const _SourceMoved();
  }

  bool _isPlain(ObjectInfo info) =>
      !_seen.isSealed(info) && !_seen.isOldEncrypted(info);

  /// Makes the record of the plain object [info] true when the bytes proved it
  /// wrong: an inner copy or move carries the stored record, and it would be
  /// one of its body then.
  Future<void> _settle(ObjectInfo info) async {
    if (info is! UnboundObjectInfo || info.recordStands) return;
    await _seen.settle(info);
    // The object has a new etag, and this transfer began with the old one.
    throw const _SourceMoved();
  }

  /// Moves the sealed object [info] with [inner]: the grant is sealed for
  /// [destKey] first, and goes into the record the move itself writes.
  Future<void> _moveSealed(
    ObjectInfo info,
    String destKey,
    MetadataRewritingMover inner,
  ) async {
    final seal = await _open(info, proveLength: info is UnboundObjectInfo);
    try {
      final entry = await _sealed.entryFor(seal, destKey);
      final opened = info.metadata[metaSeal];
      await inner.moveRewritingMetadata(info.key, destKey, (metadata) {
        if (metadata[metaSeal] != opened) throw const _SourceMoved();
        return {...metadata, metaSeal: entry};
      });
    } finally {
      seal.dispose();
    }
  }

  Future<OpenSeal> _open(ObjectInfo info, {required bool proveLength}) async {
    try {
      return await _sealed.open(
        info.key,
        info,
        (offset, length) =>
            _inner.readRange(info.key, start: offset, length: length),
        proveLength: proveLength,
      );
    } on StorageError catch (error, stack) {
      final now = await _inner.head(info.key);
      if (now?.metadata[metaSeal] == info.metadata[metaSeal] &&
          now?.size == info.size) {
        Error.throwWithStackTrace(error, stack);
      }
      throw const _SourceMoved();
    }
  }

  /// Writes the encrypted object [info] at [destKey]: a sealed one with its
  /// stored bytes and a grant for that place, an old one sealed anew. The names
  /// of a later build go along when it [moves], and a copy starts with none.
  Future<void> _carry(
    ObjectInfo info,
    String destKey, {
    required DateTime? agedFrom,
    required bool moves,
  }) async {
    if (!_seen.isSealed(info)) {
      return _sealed.write(
        destKey,
        _whileUnchanged(info, _reads.readStream(info.key)),
        WriteOptions(
          contentType: info.contentType,
          metadata: {
            ..._seen.withoutOwnNames(info.metadata),
            if (moves) ..._laterNames(info.metadata),
          },
          agedFrom: agedFrom,
        ),
      );
    }
    final seal = await _open(info, proveLength: true);
    try {
      await _inner.writeStream(
        destKey,
        _whileUnchanged(info, _inner.readStream(info.key)),
        WriteOptions(
          contentType: info.contentType,
          metadata: {
            ...withoutCellarNames(info.metadata),
            if (moves) ..._laterNames(info.metadata),
            ...carriedSealHints(info.metadata),
            metaSeal: await _sealed.entryFor(seal, destKey),
          },
          agedFrom: agedFrom,
        ),
      );
    } finally {
      seal.dispose();
    }
  }

  /// [body], then a check that the source is still [info]'s version: the
  /// commit comes after the check, so a source that moved commits nothing.
  Stream<List<int>> _whileUnchanged(
    ObjectInfo info,
    Stream<List<int>> body,
  ) async* {
    yield* body;
    final etag = info.etag;
    if (etag != null && (await _inner.head(info.key))?.etag != etag) {
      throw const _SourceMoved();
    }
  }

  /// Replaces the metadata of [key]. A sealed object keeps its seal entry and
  /// its hints, and no key is asked for. An object of the older format is
  /// sealed with the new metadata, as one conditional write.
  Future<void> replaceMetadata(
    String key, {
    required String? contentType,
    required Map<String, String> metadata,
    required String? ifMatch,
  }) async {
    final conditions = _inner.capabilities.conditions;
    for (var attempt = 1; ; attempt++) {
      final info = await _seen.head(key, proven: true);
      if (info != null && !_seen.isSealed(info)) _seen.refuseUnreadable(info);
      // Without a caller's condition, the head's etag is the condition: the
      // names that are kept are those of the object this call saw.
      final condition = ifMatch ?? (conditions ? info?.etag : null);
      try {
        if (info != null && _seen.isOldEncrypted(info)) {
          final etag = info.etag;
          if (ifMatch != null && etag != ifMatch) {
            throw PreconditionFailedError(key, expected: ifMatch, actual: etag);
          }
          return await _sealed.write(
            key,
            _whileUnchanged(info, _reads.readStream(key)),
            WriteOptions(
              contentType: contentType,
              metadata: {...metadata, ..._laterNames(info.metadata)},
              ifMatch: condition,
              agedFrom: info.agedFrom,
            ),
          );
        }
        return await _inner.replaceMetadata(
          key,
          contentType: contentType,
          metadata: {
            ...metadata,
            if (info != null) ..._kept(info),
            ..._seen.plainMark(info, metadata),
          },
          ifMatch: condition,
        );
      } on _SourceMoved {
        if (attempt >= _attempts) {
          throw WriteError(key, cause: 'the object kept being replaced');
        }
      } on PreconditionFailedError catch (error, stack) {
        if (ifMatch != null) Error.throwWithStackTrace(error, stack);
        // Never written without a condition in the end: the record of another
        // version would take the seal entry of the object there away.
        if (attempt >= _attempts) {
          Error.throwWithStackTrace(
            WriteError(key, cause: 'the object kept being replaced'),
            stack,
          );
        }
      }
    }
  }

  /// The entries of [metadata] that a later build wrote, but for the hints,
  /// which have a bound of their own.
  static Map<String, String> _laterNames(Map<String, String> metadata) => {
    for (final MapEntry(:key, :value) in laterNamesOf(metadata).entries)
      if (!isEncryptionHintName(key)) key: value,
  };

  /// The names of [info] that a change of its metadata keeps: the ones a later
  /// build wrote, and on a sealed object its entry and the hints a carry keeps.
  Map<String, String> _kept(ObjectInfo info) => {
    ..._laterNames(info.metadata),
    ...carriedSealHints(info.metadata),
    if (info.metadata[metaSeal] case final entry?) metaSeal: entry,
  };
}
