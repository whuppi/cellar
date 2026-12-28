import 'dart:async';

import 'package:cellar/src/contract/capabilities/cellar_names_stamper.dart';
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
import 'package:cellar/src/rules/object_version.dart';
import 'package:cellar/src/rules/reserved_metadata.dart';

/// The source changed while it was copied or moved. Never leaves the layer.
final class _SourceMoved implements Exception {
  const _SourceMoved();
}

/// Copies and moves objects between places, and changes their metadata, for a
/// caller that holds the keys involved.
///
/// A record holds one wrapped data key, for its own place. The data key of a
/// sealed object is sealed again for the new place, and the stored bytes go as
/// they are, when the wrapping key of that place is the one that opened the
/// source, and at the object's own place whatever its wrapping key is now. To
/// another place with another wrapping key the content is opened and sealed
/// anew, under a new data key: the holder of the source's wrapping key can know
/// the old one. An object of the encryptor format is sealed when its bytes are
/// written: by a copy, also onto its own key, and by a move.
/// A metadata change leaves the body, so it is the one call that writes a
/// record of that format.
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

  Future<SeenObject> _sourceOf(String key) async {
    final seen =
        await _seen.look(key, proven: true) ?? (throw ObjectNotFoundError(key));
    if (!_seen.isSealed(seen.judged)) _seen.refuseUnreadable(seen.judged);
    return seen;
  }

  /// [once] on the source's record, again while the source changes under it.
  Future<T> _startingOver<T>(
    String sourceKey,
    String destKey,
    Future<T> Function(SeenObject source) once,
  ) async {
    for (var attempt = 1; attempt <= _attempts; attempt++) {
      try {
        return await once(await _sourceOf(sourceKey));
      } on _SourceMoved {
        continue;
      }
    }
    throw WriteBusyError(
      destKey,
      cause: 'the source kept changing while it was copied',
    );
  }

  /// Copies [sourceKey] to [destKey]. An encrypted object stays encrypted. A
  /// sealed one onto its own key keeps its body, so only its wrapped data
  /// key is made again, in its record, where the store can change that alone.
  Future<void> copy(String sourceKey, String destKey) =>
      _startingOver(sourceKey, destKey, (source) async {
        final info = source.judged;
        if (_isPlain(info)) {
          await _settle(info);
          return _copyPlain(sourceKey, destKey);
        }
        final stamper = _inner.capabilities.ageStamps;
        if (sourceKey == destKey &&
            stamper is CellarNamesStamper &&
            _seen.isSealed(info)) {
          return _sealGrantAgain(info, stamper! as CellarNamesStamper);
        }
        await _carry(source, destKey, agedFrom: null, moves: false);
      });

  /// Moves [sourceKey] to [destKey] with [inner], the inner backend's mover,
  /// or null where it has none. The object keeps its age: one that is written
  /// again gets the stamp [ageToKeep] answers.
  Future<void> move(
    String sourceKey,
    String destKey,
    ObjectMover? inner,
    DateTime? Function(ObjectInfo source) ageToKeep,
  ) => _startingOver(sourceKey, destKey, (source) async {
    final info = source.judged;
    if (_isPlain(info) && inner != null) {
      await _settle(info);
      if (inner is! MetadataRewritingMover) {
        return _movePlain(sourceKey, destKey, inner);
      }
      // Another writer may have put a sealed object at the source since its
      // record was read: its wrapped data key opens at that place alone. The
      // record the store moves decides, not the one read before.
      return inner.moveRewritingMetadata(sourceKey, destKey, (metadata) {
        if (_hasSeal(metadata)) throw const _SourceMoved();
        return metadata;
      });
    }
    if (_seen.isSealed(info) &&
        inner is MetadataRewritingMover &&
        await _moveSealed(info, destKey, inner)) {
      return;
    }
    if (_isPlain(info)) {
      await _settle(info);
      await _copyPlain(sourceKey, destKey);
    } else {
      await _carry(source, destKey, agedFrom: ageToKeep(info), moves: true);
    }
    // The source goes only while it is the version that was carried: a write
    // that landed on it meanwhile is kept, and the move ends with the conflict.
    final condition = _inner.capabilities.conditions ? info.etag : null;
    if (condition == null) await _checkUnmoved(source.stored);
    await _inner.delete(sourceKey, ifMatch: condition);
  });

  /// Throws a [PreconditionFailedError] when the key of [stored] holds another
  /// version. A store that checks no condition is asked right before the
  /// delete: the least gap it leaves.
  Future<void> _checkUnmoved(ObjectInfo stored) async {
    final now = await _inner.head(stored.key);
    if (now == null || isSameVersion(stored, now)) return;
    throw PreconditionFailedError(
      stored.key,
      expected: stored.etag,
      actual: now.etag,
    );
  }

  /// Whether a record holds a name that the encryption layer alone writes.
  static bool _hasSeal(Map<String, String> metadata) => metadata.keys.any(
    (name) => isEncryptionFamilyName(name) && !isEncryptionHintName(name),
  );

  /// The inner copy of an unencrypted object. A sealed one that replaced it
  /// since its record was read arrives with the wrapped data key of its old
  /// place, which nobody can open: it is deleted again, and the copy starts
  /// over. Onto its own key such a copy is the other writer's object itself, in
  /// its own place, and stays.
  Future<void> _copyPlain(String sourceKey, String destKey) async {
    await _inner.copy(sourceKey, destKey);
    final copied = await _inner.head(destKey);
    if (copied == null || !_hasSeal(copied.metadata)) return;
    if (sourceKey == destKey) throw const _SourceMoved();
    await _inner.delete(
      destKey,
      ifMatch: _inner.capabilities.conditions ? copied.etag : null,
    );
    throw const _SourceMoved();
  }

  /// The move of an unencrypted object by [inner], which cannot rewrite its
  /// record. A sealed one that replaced it since its record was read arrives
  /// with the wrapped data key of its old place, where alone it opens: it goes
  /// back, and the move starts over. When the source holds an object again, that
  /// one had replaced it, so it is deleted instead.
  Future<void> _movePlain(
    String sourceKey,
    String destKey,
    ObjectMover inner,
  ) async {
    await inner.move(sourceKey, destKey);
    final moved = await _inner.head(destKey);
    if (moved == null || !_hasSeal(moved.metadata)) return;
    if (await _inner.exists(sourceKey)) {
      await _inner.delete(
        destKey,
        ifMatch: _inner.capabilities.conditions ? moved.etag : null,
      );
    } else {
      await inner.move(destKey, sourceKey);
    }
    throw const _SourceMoved();
  }

  bool _isPlain(ObjectInfo info) =>
      !_seen.isSealed(info) && !_seen.isOldEncrypted(info);

  /// Makes the record of the unencrypted object [info] true when the bytes
  /// proved it wrong: an inner copy or move carries the stored record, and it
  /// would be one of its body then.
  Future<void> _settle(ObjectInfo info) async {
    if (info is! UnboundObjectInfo || info.recordStands) return;
    await _seen.settle(info);
    // The object has a new etag, and this transfer began with the old one.
    throw const _SourceMoved();
  }

  /// Moves the sealed object [info] with [inner]: the data key is sealed for
  /// [destKey] first, and goes into the record the move itself writes. Answers
  /// false, with nothing moved, when the content must be sealed anew there.
  Future<bool> _moveSealed(
    ObjectInfo info,
    String destKey,
    MetadataRewritingMover inner,
  ) async {
    final seal = await _open(info, proveLength: info is UnboundObjectInfo);
    try {
      final entry = await _sealed.entryFor(seal, destKey);
      if (entry == null) return false;
      final opened = info.metadata[metaSeal];
      await inner.moveRewritingMetadata(info.key, destKey, (metadata) {
        if (metadata[metaSeal] != opened) throw const _SourceMoved();
        return _withEntry(metadata, entry);
      });
      return true;
    } finally {
      seal.dispose();
    }
  }

  /// [metadata], a sealed object's record, with the seal entry [entry] and the
  /// hints a carry keeps.
  static Map<String, String> _withEntry(
    Map<String, String> metadata,
    String entry,
  ) => {
    for (final MapEntry(:key, :value) in metadata.entries)
      if (!isEncryptionHintName(key)) key: value,
    ...carriedSealHints(metadata),
    metaSeal: entry,
  };

  /// Seals the data key of the sealed object [info] again under the current
  /// wrapping key, as one change of its record by [stamper]. The object keeps
  /// its etag and its times: no byte of its content changes.
  Future<void> _sealGrantAgain(
    ObjectInfo info,
    CellarNamesStamper stamper,
  ) async {
    final seal = await _open(info, proveLength: info is UnboundObjectInfo);
    try {
      // Never null at the object's own place.
      final entry = (await _sealed.entryFor(seal, info.key))!;
      final opened = info.metadata[metaSeal];
      await stamper.stampCellarNames(info.key, (metadata) {
        // The etag stays over such a change, so it does not tell another one.
        if (metadata[metaSeal] != opened) throw const _SourceMoved();
        return _withEntry(metadata, entry);
      }, ifMatch: _inner.capabilities.conditions ? info.etag : null);
    } on PreconditionFailedError {
      throw const _SourceMoved();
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

  /// Writes the encrypted object [source] at [destKey]: a sealed one with its
  /// stored bytes and a wrapped data key for that place, an old one and one for
  /// a place with another wrapping key sealed anew. The names of a later build
  /// go along when it [moves], and a copy starts with none.
  ///
  /// Onto its own key it commits over the version it read and no other, so a
  /// write that lands before the commit is never put back. A store with no
  /// conditions cannot promise that against another instance.
  Future<void> _carry(
    SeenObject source,
    String destKey, {
    required DateTime? agedFrom,
    required bool moves,
  }) async {
    final info = source.judged;
    final ontoItself = destKey == info.key && _inner.capabilities.conditions;
    try {
      await _write(
        source,
        destKey,
        agedFrom: agedFrom,
        moves: moves,
        ifMatch: ontoItself ? info.etag : null,
      );
    } on PreconditionFailedError {
      // Another writer's version is there now: the copy starts over from it.
      throw const _SourceMoved();
    }
  }

  Future<void> _write(
    SeenObject source,
    String destKey, {
    required DateTime? agedFrom,
    required bool moves,
    required String? ifMatch,
  }) async {
    final (:stored, judged: info) = source;
    final isSealed = _seen.isSealed(info);
    final entry = isSealed ? await _entryFor(info, destKey) : null;
    final metadata = {
      ...isSealed
          ? withoutCellarNames(info.metadata)
          : _seen.withoutOwnNames(info.metadata),
      if (moves) ..._laterNames(info.metadata),
    };
    WriteOptions optionsWith(Map<String, String> metadata) => WriteOptions(
      contentType: info.contentType,
      metadata: metadata,
      ifMatch: ifMatch,
      agedFrom: agedFrom,
    );
    if (entry == null) {
      return _sealed.write(
        destKey,
        _whileUnchanged(stored, _reads.readStream(info.key)),
        optionsWith(metadata),
      );
    }
    return _inner.writeStream(
      destKey,
      _whileUnchanged(stored, _inner.readStream(info.key)),
      optionsWith({
        ...metadata,
        ...carriedSealHints(info.metadata),
        metaSeal: entry,
      }),
    );
  }

  /// The entry of the sealed object [info] for [destKey], after its end is
  /// proven; null as [SealedObjects.entryFor] answers it.
  Future<String?> _entryFor(ObjectInfo info, String destKey) async {
    final seal = await _open(info, proveLength: true);
    try {
      return await _sealed.entryFor(seal, destKey);
    } finally {
      seal.dispose();
    }
  }

  /// [body], then a check that the source is still the version [stored]: the
  /// commit comes after the check, so a source that moved commits nothing.
  Stream<List<int>> _whileUnchanged(
    ObjectInfo stored,
    Stream<List<int>> body,
  ) async* {
    yield* body;
    final now = await _inner.head(stored.key);
    if (now == null || !isSameVersion(stored, now)) throw const _SourceMoved();
  }

  /// Replaces the metadata of [key], and leaves its body. A sealed object keeps
  /// its seal entry and its hints, and an object of the encryptor format stays
  /// in it. No wrapping key is asked for.
  Future<void> replaceMetadata(
    String key, {
    required String? contentType,
    required Map<String, String> metadata,
    required String? ifMatch,
  }) async {
    final conditions = _inner.capabilities.conditions;
    for (var attempt = 1; ; attempt++) {
      final seen = await _seen.look(key, proven: true);
      final info = seen?.judged;
      if (info != null && !_seen.isSealed(info)) _seen.refuseUnreadable(info);
      // Without a caller's condition, the head's etag is the condition: the
      // names that are kept are those of the object this call saw.
      final condition = ifMatch ?? (conditions ? info?.etag : null);
      try {
        // The new record states the sizes, so a body that was cut is refused
        // here, by the rule that a read has.
        if (info != null &&
            _seen.isOldEncrypted(info) &&
            await _seen.seenInfoOf(seen!.stored) == null) {
          throw const _SourceMoved();
        }
        return await _inner.replaceMetadata(
          key,
          contentType: contentType,
          metadata: {
            ...metadata,
            ..._seen.plainMark(info, metadata),
            if (info != null) ..._kept(info),
          },
          ifMatch: condition,
        );
      } on _SourceMoved {
        if (attempt >= _attempts) {
          throw WriteBusyError(key, cause: 'the object kept being replaced');
        }
      } on PreconditionFailedError catch (error, stack) {
        if (ifMatch != null) Error.throwWithStackTrace(error, stack);
        // Never written without a condition in the end: the record of another
        // version would take the seal entry of the object there away.
        if (attempt >= _attempts) {
          Error.throwWithStackTrace(
            WriteBusyError(key, cause: 'the object kept being replaced'),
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
  /// build wrote, on a sealed object its entry and the hints a carry keeps, and
  /// on one of the encryptor format the names a read of it needs.
  Map<String, String> _kept(ObjectInfo info) => {
    ..._laterNames(info.metadata),
    ...carriedSealHints(info.metadata),
    if (info.metadata[metaSeal] case final entry?) metaSeal: entry,
    if (_seen.isOldEncrypted(info)) ..._seen.oldNamesOf(info),
  };
}
