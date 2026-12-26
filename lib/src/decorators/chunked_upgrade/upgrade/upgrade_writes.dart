import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/contract/list_page.dart' show isUnreadableInfo;
import 'package:cellar/src/contract/object_info.dart';
import 'package:cellar/src/contract/storage_backend.dart';
import 'package:cellar/src/contract/write_options.dart';
import 'package:cellar/src/decorators/chunked_upgrade/chunked_old_objects.dart';
import 'package:cellar/src/decorators/chunked_upgrade/chunked_removal.dart';
import 'package:cellar/src/decorators/chunked_upgrade/upgrade/key_changes.dart';
import 'package:cellar/src/decorators/chunked_upgrade/upgrade/old_side.dart';
import 'package:cellar/src/decorators/chunked_upgrade/upgrade/upgrade_drain.dart';
import 'package:cellar/src/decorators/chunked_upgrade/upgrade/upgrade_view.dart';
import 'package:cellar/src/foundation/callbacks.dart';
import 'package:cellar/src/foundation/key_queue.dart';
import 'package:cellar/src/rules/encryption_asked.dart';
import 'package:cellar/src/rules/reserved_metadata.dart' show metaCarriedEtag;
import 'package:cellar/src/rules/write_conditions.dart';
import 'package:meta/meta.dart';

/// The chunks of an old object's body as the list-typed stream that a store's
/// writeStream reads: its element type is what the store casts to.
Stream<List<int>> listChunks(Stream<Uint8List> chunks) async* {
  yield* chunks;
}

/// Test hook: awaited by a conditional delete after it has its `ifMatch` and
/// before it takes the key's change lock. Null outside tests.
@visibleForTesting
Future<void> Function(String key)? debugBeforeConditionLock;

/// The etag a condition names in the store, given the object [current] the
/// store holds under the key. An etag a drain carried names the object it was
/// carried with. Asked under the key's change lock, so no drain moves the
/// object between the answer and the store's check.
String? conditionIn(ObjectInfo? current, String? ifMatch) {
  if (ifMatch == null || current == null) return ifMatch;
  if (current.metadata[metaCarriedEtag] != ifMatch) return ifMatch;
  return current.etag ?? ifMatch;
}

/// The etag in the store of the copy [copy] that a move made of the old object
/// whose etag is [ifMatch]. Refuses when the key holds something else: a
/// streamed write that landed after the move, or nothing.
String? _etagOfMoved(String key, ObjectInfo? copy, String ifMatch) {
  if (copy != null && copy.metadata[metaCarriedEtag] == ifMatch) {
    return copy.etag;
  }
  throw PreconditionFailedError(key, expected: ifMatch, actual: copy?.etag);
}

/// The refusal of a key shaped like a record of the old chunk layout.
InvalidKeyError _oldShapeError(String key) => InvalidKeyError(
  key,
  'This key shape belongs to the old chunk layout in this store',
);

/// Writes, copies and changes objects while old ones remain.
final class UpgradeWrites {
  /// Made once by the backend, after the parts it works with.
  UpgradeWrites({
    required this._alone,
    required this._drain,
    required this._oldSide,
    required this._view,
    required this._current,
    required this.checkNotDisposed,
    required this._doors,
    required this._reader,
    required this._old,
  });
  final KeyChanges _alone;
  final UpgradeDrain _drain;
  final OldSide _oldSide;
  final UpgradeView _view;
  final StorageBackend _current;

  /// Throws a [StateError] once the backend is disposed.
  final void Function() checkNotDisposed;
  final KeyQueue _doors;
  final OldChunkReader _reader;
  final StorageBackend _old;

  Future<void> _checkReservedWrite(String key) async {
    if (!_oldSide.isReservedKey(key)) return;
    if (await _oldSide.holds(key)) return;
    if (await _oldSide.isHiddenRecord(key)) throw _oldShapeError(key);
  }

  /// Refuses a write that asks for encryption when the current store has none,
  /// before this layer moves an old object: a refused call changes no layout.
  void _refuseEncryptionAsked(String key, WriteOptions options) {
    if (_current.capabilities.encryption) return;
    refuseEncryptionAsked(key, options, 'ChunkedBackendUpgrade');
  }

  void _checkWriteConditions(String key, WriteOptions options) {
    if (_current.capabilities.conditions) {
      checkConditionsExclusive(options);
    } else {
      refuseWriteConditions(key, options, runtimeType.toString());
    }
  }

  /// Refuses a write with [options] over the object of [key] that cannot be
  /// read, for [damage], when it carries a condition: something is there, and
  /// its etag cannot be compared.
  Future<void> _checkReplacesDamaged(
    String key,
    StorageError damage,
    WriteOptions options,
  ) async {
    // A key of the old layout's own shape cannot go to the store both share.
    final cannotGo = _oldSide.sameStore && _oldSide.isReservedKey(key);
    if (options.ifMatch != null || cannotGo) throw damage;
    if (options.ifAbsent) throw PreconditionFailedError(key);
    await _view.requireFreeKey(key);
  }

  void _checkCaller(
    String key,
    ObjectInfo? info, {
    required bool ifAbsent,
    required String? ifMatch,
  }) {
    if (!ifAbsent && ifMatch == null) return;
    final actual = info?.etag;
    if (ifAbsent ? info == null : actual == ifMatch) return;
    throw PreconditionFailedError(key, expected: ifMatch, actual: actual);
  }

  /// What `ChunkedBackendUpgrade.write` does.
  Future<void> write(
    String key,
    Uint8List bytes, [
    WriteOptions options = const WriteOptions(),
  ]) async {
    checkNotDisposed();
    _refuseEncryptionAsked(key, options);
    await _doors.run(
      key,
      () => _alone.aloneWait(key, () => _writeNow(key, bytes, options)),
    );
  }

  /// A buffered write, alone with its key. An old object that is visible with
  /// no current object beside it is checked here, against its own etag; the
  /// store then gets `ifAbsent` for the copy it lands. Every other condition
  /// reaches the store.
  Future<void> _writeNow(
    String key,
    Uint8List bytes,
    WriteOptions options,
  ) async {
    await _checkReservedWrite(key);
    _checkWriteConditions(key, options);
    final (:info, :damage) = await _view.standing(key);
    if (damage != null) {
      await _checkReplacesDamaged(key, damage, options);
      await _current.write(key, bytes, options);
      await _drain.finishAfterCommit(key);
      return;
    }
    if (_oldSide.sameStore && _oldSide.isReservedKey(key)) {
      _checkCaller(
        key,
        info,
        ifAbsent: options.ifAbsent,
        ifMatch: options.ifMatch,
      );
      final previous = await _oldSide.oldManifest(key);
      if (previous == null) throw _oldShapeError(key);
      await _oldSide.writeOldObject(key, bytes, options, previous);
      return;
    }
    final oldOnly = info != null && await _view.currentVisible(key) == null;
    if (oldOnly) {
      _checkCaller(
        key,
        info,
        ifAbsent: options.ifAbsent,
        ifMatch: options.ifMatch,
      );
    }
    await _view.requireFreeKey(key);
    final condition = conditionIn(
      await _view.currentVisible(key),
      options.ifMatch,
    );
    await _current.write(
      key,
      bytes,
      WriteOptions(
        encrypt: options.encrypt,
        encryptionKey: options.encryptionKey,
        contentType: options.contentType,
        metadata: options.metadata,
        agedFrom: options.agedFrom,
        ifAbsent: oldOnly ? options.ifMatch != null : options.ifAbsent,
        ifMatch: oldOnly ? null : condition,
      ),
    );
    await _drain.finishAfterCommit(key);
  }

  /// What `ChunkedBackendUpgrade.writeStream` does.
  Future<void> writeStream(
    String key,
    Stream<List<int>> byteStream, [
    WriteOptions options = const WriteOptions(),
  ]) async {
    checkNotDisposed();
    _refuseEncryptionAsked(key, options);
    if (_oldSide.sameStore && _oldSide.isReservedKey(key)) {
      final bytes = await _collect(byteStream, options);
      await _doors.run(
        key,
        () => _alone.aloneWait(key, () => _writeNow(key, bytes, options)),
      );
      return;
    }
    final store = await _doors.run(
      key,
      () => _alone.aloneWait(key, () async {
        final store = await _openStream(key, options);
        _drain.openFill(key);
        return store;
      }),
    );
    try {
      await _commitStream(key, byteStream, options, store);
    } finally {
      _drain.closeFill(key);
    }
    // The write stands already: its old side is removed when the change lock
    // is free, and otherwise by the drain's next run.
    try {
      final finished = await _doors.run(
        key,
        () => _alone.aloneNoWait(key, () async {
          await _drain.finishAfterCommit(key);
          return true;
        }),
      );
      if (finished == null) _drain.drainSkipped = true;
    } on StorageError {
      _drain.drainSkipped = true;
    }
  }

  /// A streamed write, for a copy, which the caller does not pace. The caller
  /// holds the door and the change lock of [key]; the bytes flow under them.
  Future<void> _writeStreamNow(
    String key,
    Stream<List<int>> byteStream,
    WriteOptions options,
  ) async {
    if (_oldSide.sameStore && _oldSide.isReservedKey(key)) {
      await _writeNow(key, await _collect(byteStream, options), options);
      return;
    }
    final store = await _openStream(key, options);
    await _commitStream(key, byteStream, options, store);
    await _drain.finishAfterCommit(key);
  }

  Future<Uint8List> _collect(
    Stream<List<int>> byteStream,
    WriteOptions options,
  ) async {
    final builder = BytesBuilder();
    await for (final chunk in byteStream) {
      builder.add(chunk);
      tell(() => options.onProgress?.call(builder.length, null));
    }
    return builder.takeBytes();
  }

  /// The door's part of a streamed write of a key that is not of an old
  /// reserved shape: the checks, and the move of a visible old object. The
  /// caller's stream then fills with no door held. Where the old object cannot
  /// move, the write goes on beside it: an `ifMatch` is then checked here and
  /// the store gets `ifAbsent`, so a move that lands while the stream fills
  /// makes the commit fail.
  Future<WriteOptions> _openStream(String key, WriteOptions options) async {
    await _checkReservedWrite(key);
    _checkWriteConditions(key, options);
    final (:info, :damage) = await _view.standing(key);
    if (damage != null) {
      await _checkReplacesDamaged(key, damage, options);
      return options;
    }
    final oldOnly = info != null && await _view.currentVisible(key) == null;
    if (oldOnly) {
      _checkCaller(
        key,
        info,
        ifAbsent: options.ifAbsent,
        ifMatch: options.ifMatch,
      );
    }
    await _view.requireFreeKey(key);
    var ifMatch = conditionIn(await _view.currentVisible(key), options.ifMatch);
    var ifAbsent = options.ifAbsent;
    if (oldOnly) {
      var moved = false;
      try {
        final answer = await _drain.moveNow(key);
        if (answer == Move.cannotMove) {
          throw KeyConflictError(key, conflictsWith: key);
        }
        moved = answer == Move.moved || answer == Move.oldLeft;
      } on CorruptedObjectError {
        moved = false;
      } on StorageFullError {
        moved = false;
      }
      if (moved) {
        if (ifMatch != null) {
          ifMatch = _etagOfMoved(key, await _current.head(key), ifMatch);
        }
      } else if (ifMatch != null) {
        ifMatch = null;
        ifAbsent = true;
      }
    }
    return WriteOptions(
      encrypt: options.encrypt,
      encryptionKey: options.encryptionKey,
      contentType: options.contentType,
      metadata: options.metadata,
      onProgress: options.onProgress,
      agedFrom: options.agedFrom,
      ifMatch: ifMatch,
      ifAbsent: ifAbsent,
    );
  }

  /// Streams [byteStream] into the current store under [store]. The stream runs
  /// with no door and no change lock held: the caller paces it. A condition the
  /// store refuses names the caller's `ifMatch`.
  Future<void> _commitStream(
    String key,
    Stream<List<int>> byteStream,
    WriteOptions options,
    WriteOptions store,
  ) async {
    try {
      await _current.writeStream(key, byteStream, store);
    } on PreconditionFailedError {
      throw PreconditionFailedError(key, expected: options.ifMatch);
    }
  }

  /// What `ChunkedBackendUpgrade.delete` does.
  Future<void> delete(String key, {String? ifMatch}) async {
    checkNotDisposed();
    if (ifMatch != null) await debugBeforeConditionLock?.call(key);
    await _doors.run(
      key,
      () => _alone.aloneWait(key, () => _deleteNow(key, ifMatch)),
    );
  }

  /// Deletes the object of [key] that this call sees. A rewrite of the old
  /// manifest between the read and step 1 fails step 1; a caller without a
  /// condition then reads again.
  Future<void> _deleteNow(String key, String? ifMatch) async {
    if (!_current.capabilities.conditions) {
      refuseMatchCondition(key, ifMatch, runtimeType.toString());
    }
    for (var attempt = 1; ; attempt++) {
      try {
        return await _deleteOnce(key, ifMatch);
      } on ManifestMoved {
        if (ifMatch != null || attempt == 3) {
          throw PreconditionFailedError(key, expected: ifMatch);
        }
      }
    }
  }

  Future<void> _deleteOnce(String key, String? ifMatch) async {
    ObjectInfo? current;
    ObjectInfo? seen;
    StorageError? damage;
    StorageError? oldDamage;
    try {
      current = await _view.currentVisible(key);
    } on StorageError catch (error, stack) {
      if (!isUnreadableInfo(error)) Error.throwWithStackTrace(error, stack);
      damage = error;
    }
    try {
      seen = await _oldSide.oldRecord(key);
    } on StorageError catch (error, stack) {
      if (!isUnreadableInfo(error)) Error.throwWithStackTrace(error, stack);
      oldDamage = error;
    }
    if (current == null) damage ??= oldDamage;
    if (damage != null) {
      // The object cannot be read: no etag can be compared, and nothing of it
      // is needed to remove it.
      if (ifMatch != null) throw damage;
      // The old side first, so it never shows again when the call ends here.
      await _markOld(key);
      if (!await _oldSide.isHiddenRecord(key)) await _current.delete(key);
      await _drain.finishAfterCommit(key);
      return;
    }
    final manifestKey = _reader.manifestKey(key);
    final manifest = seen == null
        ? null
        : _reader.manifestOfEntry(manifestKey, seen);
    if (current == null && manifest == null) {
      // A move lands its copy before it removes the record, so a second read of
      // current sees a copy that the first read missed.
      current = await _view.currentVisible(key);
    }
    final visible =
        current ?? (manifest == null ? null : _oldSide.oldInfo(key, manifest));
    final condition = conditionIn(current, ifMatch);
    if (visible == null) {
      if (condition != null) {
        throw PreconditionFailedError(key, expected: condition);
      }
      await _drain.finishAfterCommit(key);
      return;
    }
    if (condition != null && visible.etag != condition) {
      throw PreconditionFailedError(
        key,
        expected: condition,
        actual: visible.etag,
      );
    }
    // Step 1 removes the manifest this call saw. A rewrite of it since that
    // read fails the step, and the call reads again.
    if (manifest != null && seen != null) {
      try {
        await markRemoved(_old, manifestKey, seen);
      } on PreconditionFailedError {
        throw const ManifestMoved();
      }
    }
    if (oldDamage != null) await _markOld(key);
    if (current != null) {
      await _current.delete(
        key,
        ifMatch: condition != null && _current.capabilities.conditions
            ? condition
            : null,
      );
    }
    await _drain.finishAfterCommit(key);
  }

  /// Step 1 of a removal; a manifest that changed since it was read starts the
  /// delete again.
  Future<void> _markOld(String key) async {
    try {
      await _oldSide.markOld(key, evenUnread: true);
    } on PreconditionFailedError {
      throw const ManifestMoved();
    }
  }

  /// What `ChunkedBackendUpgrade.deletePrefix` does.
  Future<void> deletePrefix(String prefix) async {
    checkNotDisposed();
    final keys = await _view.visibleKeys(prefix);
    for (final key in keys) {
      await delete(key);
    }
  }

  /// What `ChunkedBackendUpgrade.copy` does.
  Future<void> copy(String sourceKey, String destKey) async {
    checkNotDisposed();
    await _doors.runAll([
      sourceKey,
      destKey,
    ], () => _copyNow(sourceKey, destKey));
  }

  /// The source is pinned before the destination's change lock is taken, so a
  /// change holds no lock while it waits for a pin. Its info and bytes come
  /// from the one read under the pin.
  Future<void> _copyNow(String sourceKey, String destKey) async {
    await _checkReservedWrite(destKey);
    final source = await _view.openPinned(sourceKey);
    if (source == null) throw ObjectNotFoundError(sourceKey);
    try {
      await _alone.aloneWait(
        destKey,
        () => _writeStreamNow(
          destKey,
          source.openBody(),
          WriteOptions(
            contentType: source.info.contentType,
            metadata: source.info.metadata,
          ),
        ),
      );
    } finally {
      await source.end();
    }
  }

  /// What `ChunkedBackendUpgrade.replaceMetadata` does.
  Future<void> replaceMetadata(
    String key, {
    String? contentType,
    Map<String, String> metadata = const {},
    String? ifMatch,
  }) async {
    checkNotDisposed();
    if (ifMatch != null) await debugBeforeConditionLock?.call(key);
    await _doors.run(
      key,
      () => _alone.aloneWait(
        key,
        () => _replaceMetadataNow(
          key,
          contentType: contentType,
          metadata: metadata,
          ifMatch: ifMatch,
        ),
      ),
    );
  }

  Future<void> _replaceMetadataNow(
    String key, {
    String? contentType,
    required Map<String, String> metadata,
    String? ifMatch,
  }) async {
    if (!_current.capabilities.conditions) {
      refuseMatchCondition(key, ifMatch, runtimeType.toString());
    }
    final info = await _view.visibleInfo(key);
    if (info == null) throw ObjectNotFoundError(key);
    final condition = conditionIn(await _view.currentVisible(key), ifMatch);
    if (condition != null && info.etag != condition) {
      throw PreconditionFailedError(
        key,
        expected: condition,
        actual: info.etag,
      );
    }
    if (_oldSide.sameStore && _oldSide.isReservedKey(key)) {
      final manifest = await _oldSide.oldManifest(key);
      if (manifest != null) {
        final bytes = await _oldSide.oldRead(key, manifest);
        await _oldSide.writeOldObject(
          key,
          bytes,
          WriteOptions(contentType: contentType, metadata: metadata),
          manifest,
        );
        return;
      }
    }
    var movedOld = false;
    final currentInfo = await _current.head(key);
    // A copy that carries an old object's etag may be one that a crash left
    // unchecked. The change would take that mark away, so the move ends first.
    final unchecked =
        currentInfo != null &&
        currentInfo.metadata.containsKey(metaCarriedEtag) &&
        await _oldSide.oldManifest(key) != null;
    if (currentInfo == null ||
        unchecked ||
        await _oldSide.isHiddenRecord(key)) {
      var answer = await _drain.moveNow(key);
      for (var attempt = 2; answer == Move.stale && attempt <= 3; attempt++) {
        answer = await _drain.moveNow(key);
      }
      if (answer == Move.stale) {
        throw WriteBusyError(key, cause: 'the object changed on every try');
      }
      // Beside a copy the old object is hidden, so the change goes to the copy,
      // which the open write replaces when it commits. The change takes the mark
      // of a copy away, and the open write may fail, so the copy is checked here.
      // The mark cannot stay instead: the open write may commit just before the
      // change, and the mark would then make its object look like a move's copy.
      final toCopy = unchecked && answer == Move.writing;
      if (toCopy && !await _drain.copyMatches(key)) {
        throw WriteBusyError(
          key,
          cause:
              'the object is being written, and what is stored now is not a '
              'whole copy of the older object: try again after that write',
        );
      }
      if (!toCopy && (answer == Move.cannotMove || answer == Move.writing)) {
        // The object stays in the old layout, where it takes the new metadata
        // and stays readable.
        final manifest = await _oldSide.oldManifest(key);
        if (manifest == null) throw ObjectNotFoundError(key);
        final bytes = await _oldSide.oldRead(key, manifest);
        await _oldSide.writeOldObject(
          key,
          bytes,
          WriteOptions(contentType: contentType, metadata: metadata),
          manifest,
        );
        return;
      }
      movedOld = true;
    }
    // The caller's etag named the old object, so the copy's etag is read here,
    // inside the lock, after our own move.
    String? storeIfMatch = condition;
    if (movedOld && ifMatch != null) {
      storeIfMatch = _etagOfMoved(key, await _current.head(key), ifMatch);
    }
    await _current.replaceMetadata(
      key,
      contentType: contentType,
      metadata: metadata,
      ifMatch: storeIfMatch,
    );
  }
}
