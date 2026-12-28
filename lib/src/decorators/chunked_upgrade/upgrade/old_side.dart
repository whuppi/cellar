import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/src/contract/capabilities/durable_point.dart';
import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/contract/list_page.dart' show isUnreadableInfo;
import 'package:cellar/src/contract/object_info.dart';
import 'package:cellar/src/contract/storage_backend.dart';
import 'package:cellar/src/contract/write_options.dart';
import 'package:cellar/src/decorators/chunked_upgrade/chunked_key_holds.dart';
import 'package:cellar/src/decorators/chunked_upgrade/chunked_old_objects.dart';
import 'package:cellar/src/decorators/chunked_upgrade/chunked_pins.dart';
import 'package:cellar/src/decorators/chunked_upgrade/chunked_removal.dart';
import 'package:cellar/src/decorators/chunked_upgrade/upgrade/key_changes.dart';
import 'package:cellar/src/foundation/event_loop/loop_share.dart';
import 'package:cellar/src/rules/error_rekeying.dart';
import 'package:cellar/src/rules/reserved_metadata.dart' show metaCarriedEtag;

/// The chunk size of a write that replaces an object with one chunk: the
/// size the old layout has always written.
const int _defaultChunkSize = 64 * 1024;

/// What a removal of one key's record answered.
enum Removal {
  /// Every old record is gone.
  done,

  /// Some stay: a read holds them, or the removal could not run alone.
  left,
}

/// The objects of the old layout: found, read, and their records removed.
final class OldSide {
  /// Made once by the backend, after the parts it works with.
  OldSide({
    required this._alone,
    required this._old,
    required this._current,
    required this._reader,
    required this._pins,
    required this._holds,
  });
  final KeyChanges _alone;
  final StorageBackend _old;
  final StorageBackend _current;
  final OldChunkReader _reader;
  final OldPins _pins;
  final ChunkedKeyHolds _holds;

  /// Whether both layouts lie in one store.
  bool get sameStore => identical(_old, _current);

  /// Whether [key] has the shape of a record of the old layout.
  bool isReservedKey(String key) => _reader.isReservedKey(key);

  /// The old object at [key], or null. One whose manifest cannot be read is its
  /// error, which names [key].
  Future<OldChunkObject?> oldManifest(String key) =>
      _naming(key, () => _reader.manifestOf(_old, key));

  /// Whether an old object stands at [key], one that cannot be read included.
  Future<bool> holds(String key) async {
    try {
      return await oldManifest(key) != null;
    } on StorageError catch (error, stack) {
      if (!isUnreadableInfo(error)) Error.throwWithStackTrace(error, stack);
      return true;
    }
  }

  /// The record at the manifest key of [key], a manifest or a removal record,
  /// or null. One that cannot be read is its error, which names [key].
  Future<ObjectInfo?> oldRecord(String key) =>
      _naming(key, () => _old.head(_reader.manifestKey(key)));

  Future<T> _naming<T>(String key, Future<T> Function() read) async {
    try {
      return await read();
    } on StorageError catch (error, stack) {
      Error.throwWithStackTrace(rekeyed(error, key), stack);
    }
  }

  /// What a caller sees of an old object.
  ObjectInfo oldInfo(String key, OldChunkObject manifest) => ObjectInfo(
    key: key,
    size: manifest.size,
    storedBytes: manifest.size,
    contentType: manifest.contentType,
    metadata: {
      for (final entry in manifest.metadata.entries)
        if (entry.key != metaCarriedEtag) entry.key: entry.value,
    },
    lastModified: manifest.lastModified,
    encrypted: false,
    etag: oldEtag(manifest),
    agedFrom: null,
  );

  /// The etag an object has in the old layout: the time and generation its
  /// manifest names.
  String oldEtag(OldChunkObject manifest) =>
      't${manifest.lastModified.millisecondsSinceEpoch}g${manifest.generation}';

  /// Whether [recordKey], a key of the current store, is one of the old layer's
  /// records. A reserved old shape is hidden when the old store holds a record
  /// by that name; in one store every such name is. The old and current
  /// backends may be two instances of one folder, which `identical` cannot see.
  Future<bool> isHiddenRecord(String recordKey) async {
    if (!isReservedKey(recordKey)) return false;
    if (sameStore) return true;
    return _old.exists(recordKey);
  }

  /// The body of an old object.
  Future<Uint8List> oldRead(String key, OldChunkObject manifest) =>
      _naming(key, () => _reader.read(_old, manifest));

  /// Throws when [manifest] leaves chunks of its object uncounted.
  Future<void> refuseUncounted(String key, OldChunkObject manifest) =>
      _naming(key, () => _reader.refuseUncounted(_old, manifest));

  /// The body of an old object as its chunks, streamed in order.
  Stream<Uint8List> oldBody(OldChunkObject manifest) => _reader
      .body(_old, manifest)
      .handleError(
        (Object error, StackTrace stack) => Error.throwWithStackTrace(
          rekeyed(error as StorageError, manifest.key),
          stack,
        ),
        test: (error) => error is StorageError,
      );

  /// A range of the body of an old object.
  Future<Uint8List> oldReadRange(
    String key,
    OldChunkObject manifest,
    int start,
    int length,
  ) => _naming(key, () => _reader.readRange(_old, manifest, start, length));

  /// Deletes the chunks under [key] that [manifest] does not name, or every
  /// chunk under [key] when [manifest] is null. A pin holds them back, and the
  /// key then owes the removal.
  Future<void> reapOldChunks(String key, OldChunkObject? manifest) async {
    try {
      await _unpinnedReap(
        key,
        () => _reader.reapChunks(_old, key, named: manifest),
      );
    } on StorageError {
      // A leftover is a cost; the next write or open reaps it.
    }
  }

  /// Runs [reap], the deletion of chunks under [key], with no pin of [key] held
  /// by this instance or by another. A pin holds it back: the key then owes the
  /// removal, and the answer is false. Without key locks only this instance's
  /// pins are seen, and the notice says so.
  Future<bool> _unpinnedReap(String key, Future<bool> Function() reap) async {
    if (_pins.isPinned(key)) {
      _pins.owe(key);
      return false;
    }
    if (!_holds.offered) {
      _alone.unsafe = true;
      return reap();
    }
    final hold = await _holds.pinExclusiveNoWait(key);
    if (hold == null) {
      _pins.owe(key);
      return false;
    }
    try {
      if (!hold.holds) _alone.unsafe = true;
      return await reap();
    } finally {
      await hold.release();
    }
  }

  /// Replaces the object [previous] in the old layout, for a key the current
  /// store cannot take. It never creates an object where none stands: the
  /// caller has read [previous] under the key's change lock.
  Future<void> writeOldObject(
    String key,
    Uint8List bytes,
    WriteOptions options,
    OldChunkObject previous,
  ) async {
    // Above the live manifest: no pinned chunk lies above it.
    final generation = previous.generation + 1;
    final chunkSize = await _replacedChunkSize(previous);
    final chunkCount = bytes.isEmpty
        ? 0
        : (bytes.length + chunkSize - 1) ~/ chunkSize;
    for (var i = 0; i < chunkCount; i++) {
      final start = i * chunkSize;
      final end = start + chunkSize < bytes.length
          ? start + chunkSize
          : bytes.length;
      await _old.write(
        _reader.chunkKey(key, generation, i),
        Uint8List.sublistView(bytes, start, end),
        WriteOptions(
          encrypt: options.encrypt,
          contentType: options.contentType,
        ),
      );
      if (LoopShare.due() case final turn?) await turn;
    }
    await _old.write(
      _reader.manifestKey(key),
      Uint8List(0),
      WriteOptions(
        contentType: options.contentType,
        metadata: _reader.manifestMetadata(
          metadata: options.metadata,
          generation: generation,
          chunkCount: chunkCount,
          totalSize: bytes.length,
        ),
      ),
    );
    await reapOldChunks(
      key,
      OldChunkObject(
        key: key,
        generation: generation,
        chunkCount: chunkCount,
        size: bytes.length,
        contentType: options.contentType,
        metadata: options.metadata,
        lastModified: DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
      ),
    );
  }

  /// The chunk size of a write that replaces [previous]: the length of its
  /// chunk 0 when it has more than one chunk, else 64 KiB. The old layout finds
  /// a range by the length of chunk 0, so the new chunks must have that length.
  Future<int> _replacedChunkSize(OldChunkObject previous) async {
    if (previous.chunkCount <= 1) return _defaultChunkSize;
    final chunk = await _old.head(
      _reader.chunkKey(previous.key, previous.generation, 0),
    );
    if (chunk == null || chunk.size == 0) {
      throw CorruptedObjectError(
        previous.key,
        cause: 'the first chunk the manifest names is missing or empty',
      );
    }
    return chunk.size;
  }

  /// The old objects under [prefix]: those with a live manifest, those with a
  /// removal record, and those whose record cannot be read, which stand all the
  /// same. One walk of the old store.
  Future<({List<String> live, List<String> removed, List<String> unreadable})>
  oldKeys(String prefix) async {
    final live = <String>[];
    final removed = <String>[];
    final unreadable = <String>[];
    var met = 0;
    await for (final entry in _old.walk(prefix, withInfo: true)) {
      if (LoopShare.dueAt(met++) case final turn?) await turn;
      final info = entry.info;
      final owner = _reader.keyOfManifest(entry.key);
      if (owner == null || !owner.startsWith(prefix)) continue;
      if (info == null) {
        unreadable.add(owner);
      } else if (isRemovalRecord(info)) {
        removed.add(owner);
      } else if (_reader.manifestOfEntry(entry.key, info) != null) {
        live.add(owner);
      }
    }
    return (live: live, removed: removed, unreadable: unreadable);
  }

  /// Step 1 of a removal: the live manifest of [key], if there is one, becomes
  /// a removal record, once the current object that replaces it survives any
  /// power cut that the record survives. The caller sees a store error. A damaged
  /// manifest names no chunks to keep for a reader: it goes, with every chunk
  /// under the key. One whose read failed ([ReadError]) may be whole, so it stays
  /// for the sweep unless [evenUnread], for a caller that deletes the object
  /// itself.
  Future<void> markOld(String key, {bool evenUnread = false}) async {
    final manifestKey = _reader.manifestKey(key);
    final ObjectInfo? info;
    try {
      info = await oldRecord(key);
    } on StorageError catch (error, stack) {
      if (!isUnreadableInfo(error) || (error is ReadError && !evenUnread)) {
        Error.throwWithStackTrace(error, stack);
      }
      await durablePointOf(_current)?.reach(source: durablePointOf(_old));
      await _old.delete(manifestKey);
      await reapOldChunks(key, null);
      return;
    }
    if (info == null || isRemovalRecord(info)) return;
    if (_reader.manifestOfEntry(manifestKey, info) == null) return;
    await durablePointOf(_current)?.reach(source: durablePointOf(_old));
    await markRemoved(_old, manifestKey, info);
  }

  /// Steps 2 and 3 for the removal record of [key], when there is one. A pin
  /// owes them; a store error leaves the record for the next try.
  Future<Removal> reapRecord(String key) async {
    final record = await _old.head(_reader.manifestKey(key));
    if (record == null) return Removal.done;
    if (!isRemovalRecord(record)) return Removal.left;
    final done = await _unpinnedReap(
      key,
      () => removeRecorded(_old, _reader, key, record),
    );
    return done ? Removal.done : Removal.left;
  }

  /// The chunks under [key] that no manifest and no record names: removed only
  /// in one store, and never under a pin.
  Future<void> reapOrphans(String key) async {
    if (_pins.isPinned(key)) return;
    if (!await _old.exists(_reader.chunkKey(key, 0, 0))) return;
    await _unpinnedReap(key, () => _reader.reapChunks(_old, key));
  }
}
