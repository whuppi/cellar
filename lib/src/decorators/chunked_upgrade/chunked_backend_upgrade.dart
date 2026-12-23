import 'dart:async';
import 'dart:typed_data';

import 'package:meta/meta.dart';

import 'package:cellar/src/core/backend_capabilities.dart';
import 'package:cellar/src/core/clock.dart';
import 'package:cellar/src/core/conditions.dart';
import 'package:cellar/src/core/crc32.dart';
import 'package:cellar/src/core/dispose_guard.dart';
import 'package:cellar/src/core/errors.dart';
import 'package:cellar/src/core/key_queue.dart';
import 'package:cellar/src/core/leftover_sweeper.dart';
import 'package:cellar/src/core/list_page.dart';
import 'package:cellar/src/core/object_info.dart';
import 'package:cellar/src/core/storage_backend.dart';
import 'package:cellar/src/core/write_options.dart';
import 'package:cellar/src/decorators/chunked_upgrade/chunked_ladder.dart';
import 'package:cellar/src/decorators/chunked_upgrade/chunked_old_objects.dart';
import 'package:cellar/src/decorators/chunked_upgrade/chunked_pins.dart';
import 'package:cellar/src/decorators/chunked_upgrade/chunked_removal.dart';
import 'package:cellar/src/event_loop/event_loop.dart';

/// The longest the drain works before it lets the event loop turn: half a
/// frame at 60 Hz. A choice, not a measurement.
@visibleForTesting
Duration chunkedUpgradeSlice = const Duration(milliseconds: 8);

/// Test hook: awaited by the drain after it has read an old object and checked
/// that it is still the one it chose, before it writes the copy into the
/// current backend. Null outside tests.
@visibleForTesting
Future<void> Function(String key)? debugBeforeMoveWrite;

/// Test hook: awaited by the drain after the copy is in the current backend
/// and before the old records of the object are removed. Null outside tests.
@visibleForTesting
Future<void> Function(String key)? debugAfterMoveWrite;

/// Test hook: awaited by a read after it has chosen an old object's records and
/// before it reads their chunks. Null outside tests.
@visibleForTesting
Future<void> Function(String key)? debugBeforeOldRead;

Duration _sliceStart = systemClock.monotonic();

/// Lets the event loop turn when this drain has worked for a slice.
Future<void> _breathe() async {
  if (systemClock.monotonic() - _sliceStart < chunkedUpgradeSlice) return;
  await eventLoopTurn();
  _sliceStart = systemClock.monotonic();
}

/// The chunk owner's engine and public decorator: it serves and drains the
/// objects an old chunk stack left in a plain backend.
///
/// It shares no reader with the IndexedDB reader
/// (`lib/src/backends/indexed_db/format/from_1/indexed_db_from_1_reader.dart`),
/// because the two records are different formats:
/// - here the old records are objects in a [StorageBackend]: a manifest's
///   content type, metadata and date are the `ObjectInfo` of the manifest
///   object, and a chunk's bytes are the bytes of the object at its chunk
///   key; an IndexedDB row carries its body and fields in the row itself,
///   and a manifest row has no body;
/// - the old manifest metadata is read from `ObjectInfo.metadata`, while the
///   IndexedDB reader reads a JS row object where a missing number reads as 0;
/// - this layout takes canonical bounded chunk numbers, and the IndexedDB
///   reader accepts any digits;
/// - this engine has no database transaction: it removes old records by exact
///   key through the old backend, and hides the old record keys from the
///   current backend's listing by shape when both backends are the same
///   object.
///
/// The reader is frozen in `from_1/chunked_from_1_reader.dart` and reached
/// through `chunked_ladder.dart`; the engine writes new objects through
/// `current` and drains the old objects one at a time in the background. A
/// streamed write moves a visible old object first, then streams with no door
/// held. A
/// stack that names it compiles where the old layer stood: put the backend
/// that held the records as `oldStore` and the backend that holds objects
/// now as `current`; for a folder that was both, they are the same object.
///
/// Retirement: never (a store any released version wrote opens in every later
/// version).
class ChunkedBackendUpgrade with DisposeGuard implements StorageBackend {
  /// Serves and drains the old chunk records of `oldStore` into `current`.
  ChunkedBackendUpgrade({
    required StorageBackend oldStore,
    required StorageBackend current,
    void Function(String)? onNotice,
  }) : _old = oldStore {
    _current = current;
    _onNotice = onNotice;
    _drainFuture = Future<void>.microtask(_drain);
  }

  final StorageBackend _old;
  late final OldChunkReader _reader = openChunkedReader();
  late final StorageBackend _current;
  late final void Function(String)? _onNotice;
  Future<void> _drainFuture = Future<void>.value();

  /// One door per key: every operation on a key, and the drain's move of it,
  /// runs inside it, so a user operation and a move of the same key never
  /// interleave within this instance. The bytes of a streamed write are the one
  /// exception: the caller paces them, so they flow with no door held.
  final KeyQueue _doors = KeyQueue();

  /// The pins of open streams of old objects, and the removals they owe.
  final OldPins _pins = OldPins();

  /// Removals finished after a pin ended, which [dispose] waits for.
  final Set<Future<void>> _finishing = {};
  bool _draining = false;
  bool _closing = false;
  bool _loggedRun = false;
  int _moved = 0;

  bool get _sameStore => identical(_old, _current);

  bool _isReservedKey(String key) => _reader.isReservedKey(key);

  Future<void> _checkReservedWrite(String key) async {
    if (!_isReservedKey(key)) return;
    if (await _oldManifest(key) != null) return;
    if (await _isHiddenRecord(key)) {
      throw InvalidKeyError(
        key,
        'This key shape belongs to the old chunk layout in this store',
      );
    }
  }

  @override
  String get disposeLabel => 'ChunkedBackendUpgrade';

  late final _UpgradeLeftovers _leftovers = _UpgradeLeftovers(this);

  @override
  late final BackendCapabilities capabilities = BackendCapabilities(
    volumes: _current.capabilities.volumes,
    mover: null,
    storedBytes: null,
    conditions: _current.capabilities.conditions,
    otherWriters: null,
    verifier: null,
    materializer: null,
    persistence: _current.capabilities.persistence,
    leftovers: _leftovers,
    ageStamps: null,
    clearer: null,
    keyLocks: null,
  );

  // ── Old records ─────────────────────────────────────────────────────

  Future<OldChunkObject?> _oldManifest(String key) =>
      _reader.manifestOf(_old, key);

  ObjectInfo _oldInfo(String key, OldChunkObject manifest) => ObjectInfo(
    key: key,
    size: manifest.size,
    storedBytes: manifest.size,
    contentType: manifest.contentType,
    metadata: manifest.metadata,
    lastModified: manifest.lastModified,
    encrypted: false,
    etag:
        't${manifest.lastModified.millisecondsSinceEpoch}g${manifest.generation}',
    agedFrom: null,
  );

  /// Whether [recordKey], a key of the current store, is one of the old layer's
  /// records. A reserved old shape is hidden when the old store holds a record
  /// by that name; in one store every such name is. The old and current
  /// backends may be two instances of one folder, which `identical` cannot see.
  Future<bool> _isHiddenRecord(String recordKey) async {
    if (!_isReservedKey(recordKey)) return false;
    if (_sameStore) return true;
    return await _old.head(recordKey) != null;
  }

  Future<ObjectInfo?> _currentVisible(String key) async {
    final info = await _current.head(key);
    return info != null && !await _isHiddenRecord(key) ? info : null;
  }

  /// The object a caller sees under [key], or null. Absence is read twice: a
  /// move copies before it removes the old records, so the second read of
  /// current sees a copy that a first read missed.
  Future<ObjectInfo?> _visibleInfo(String key) async {
    final currentInfo = await _currentVisible(key);
    if (currentInfo != null) return currentInfo;
    final old = await _oldManifest(key);
    if (old != null) return _oldInfo(key, old);
    return _currentVisible(key);
  }

  Future<Uint8List> _oldRead(String key, OldChunkObject manifest) =>
      _reader.read(_old, manifest);

  Future<Uint8List> _oldReadRange(
    String key,
    OldChunkObject manifest,
    int start,
    int length,
  ) => _reader.readRange(_old, manifest, start, length);

  /// Deletes the chunks under [key] that [manifest] does not name, or every
  /// chunk under [key] when [manifest] is null. A pin holds them back, and the
  /// key then owes the removal.
  Future<void> _reapOldChunks(String key, OldChunkObject? manifest) async {
    if (_pins.isPinned(key)) {
      _pins.owe(key);
      return;
    }
    try {
      await _reader.reapChunks(_old, key, named: manifest);
    } on StorageError {
      // A leftover is a cost; the next write or open reaps it.
    }
  }

  Future<void> _writeOldObject(
    String key,
    Uint8List bytes,
    WriteOptions options,
    OldChunkObject? previous,
  ) async {
    // Above the live manifest: no pinned chunk lies above it.
    final generation = (previous?.generation ?? -1) + 1;
    final crc32 = previous?.crc32 == null ? null : Crc32.text(Crc32.of(bytes));
    const chunkSize = 4 * 1024 * 1024;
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
        WriteOptions(contentType: options.contentType),
      );
      await _breathe();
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
          crc32: crc32,
        ),
      ),
    );
    await _reapOldChunks(
      key,
      OldChunkObject(
        key: key,
        generation: generation,
        chunkCount: chunkCount,
        size: bytes.length,
        contentType: options.contentType,
        metadata: options.metadata,
        lastModified: DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
        crc32: crc32,
      ),
    );
  }

  // ── The old record keys a listing must hide and the drain must remove ─

  /// The old objects under [prefix]: those with a live manifest, and those
  /// with a removal record. One walk of the old store.
  Future<({List<String> live, List<String> removed})> _oldKeys(
    String prefix,
  ) async {
    final live = <String>[];
    final removed = <String>[];
    await for (final entry in _old.walk(prefix, withInfo: true)) {
      final info = entry.info;
      final owner = _reader.keyOfManifest(entry.key);
      if (info == null || owner == null || !owner.startsWith(prefix)) continue;
      if (isRemovalRecord(info)) {
        removed.add(owner);
      } else if (_reader.manifestOfEntry(entry.key, info) != null) {
        live.add(owner);
      }
    }
    return (live: live, removed: removed);
  }

  /// The keys under [prefix]: the old layer is listed first, the current layer
  /// second, and the two are joined. Invariant: a move writes the current copy
  /// before it removes the old records, and only moves old to current. A key
  /// that is not in the old pass has therefore moved before that pass, so the
  /// current pass, which starts later, sees it. A key is never missed.
  Future<List<String>> _visibleKeys(String prefix) async {
    final keys = <String>{...(await _oldKeys(prefix)).live};
    await for (final entry in _current.walk(prefix)) {
      if (!await _isHiddenRecord(entry.key)) keys.add(entry.key);
    }
    return keys.toList()..sort();
  }

  // ── The drain ───────────────────────────────────────────────────────

  /// Moves one old object to the current backend, checks the copy, and removes
  /// its old side. The caller holds the key's door, so the copy has no writer
  /// but this instance; a mismatch is corruption.
  ///
  /// Only this instance writes the key while the door is held, so the bytes
  /// read are the bytes copied; the copy is written only when no current
  /// object exists, so it never replaces one a user wrote.
  Future<_Move> _moveNow(String key) async {
    if (_sameStore && _isReservedKey(key)) return _Move.cannotMove;
    final manifest = await _oldManifest(key);
    if (manifest == null) return _Move.moved;
    final existing = await _current.head(key);
    if (existing != null && !await _isHiddenRecord(key)) {
      // A new object already replaced it (a crash between the write and the
      // removal of the old side): the old side is garbage.
      return _retireAfterCopy(key);
    }
    final Uint8List bytes;
    try {
      bytes = await _oldRead(key, manifest);
    } on ObjectNotFoundError {
      return _Move.moved;
    }
    final read = await _oldManifest(key);
    if (read == null) return _Move.moved;
    if (read.generation != manifest.generation) return _Move.stale;
    await debugBeforeMoveWrite?.call(key);
    final crc = Crc32.of(bytes);
    try {
      await _writeIfAbsent(key, bytes, manifest);
    } on PreconditionFailedError {
      // A user wrote the current object meanwhile: the old side is stale.
      return _retireAfterCopy(key);
    } on StorageFullError catch (error, stack) {
      Error.throwWithStackTrace(error, stack);
    } on KeyConflictError {
      // The current store cannot hold the key beside an object above or below it
      // (a folder and an object cannot share a name). The object stays in the old
      // layout: the drain skips it, and a replaceMetadata of it writes there.
      return _Move.cannotMove;
    }
    Uint8List? back;
    try {
      back = await _current.read(key);
    } on CorruptedObjectError {
      back = null;
    }
    if (back == null || back.length != bytes.length || Crc32.of(back) != crc) {
      // Delete the bad copy, so the old object is the visible one. If this
      // delete fails too, the next open finds the bad copy current and takes it
      // for a finished move: the old side goes and the object reads the bad copy.
      await _current.delete(key);
      throw CorruptedObjectError(
        key,
        cause: 'the moved copy did not match the bytes read',
      );
    }
    await debugAfterMoveWrite?.call(key);
    return _retireAfterCopy(key);
  }

  /// The old side of [key] after its copy stands: step 1, then steps 2 and 3
  /// unless a pin or a store error holds them. A store error at step 1 leaves
  /// the old object beside the copy, which reads prefer.
  Future<_Move> _retireAfterCopy(String key) async {
    try {
      await _markOld(key);
    } on StorageError {
      return _Move.oldLeft;
    }
    return await _reapRecord(key) == _Removal.done
        ? _Move.moved
        : _Move.oldLeft;
  }

  /// Step 1 of a removal: the live manifest of [key], if there is one, becomes
  /// a removal record. The caller sees a store error.
  Future<void> _markOld(String key) async {
    final manifestKey = _reader.manifestKey(key);
    final info = await _old.head(manifestKey);
    if (info == null || isRemovalRecord(info)) return;
    if (_reader.manifestOfEntry(manifestKey, info) == null) return;
    await markRemoved(_old, manifestKey, info);
  }

  /// Steps 2 and 3 for the removal record of [key], when there is one. A pin
  /// owes them; a store error leaves the record for the next try.
  Future<_Removal> _reapRecord(String key) async {
    final record = await _old.head(_reader.manifestKey(key));
    if (record == null) return _Removal.done;
    if (!isRemovalRecord(record)) return _Removal.left;
    if (_pins.isPinned(key)) {
      _pins.owe(key);
      return _Removal.left;
    }
    return await removeRecorded(_old, _reader, key, record)
        ? _Removal.done
        : _Removal.left;
  }

  /// Finishes what [key] owes: the chunks a pin held back, and its removal
  /// record. Answers whether nothing is left. The caller holds the door.
  Future<bool> _finishNow(String key) async {
    if (_pins.isPinned(key)) {
      _pins.owe(key);
      return false;
    }
    _pins.clearOwed(key);
    final manifest = await _oldManifest(key);
    if (manifest != null) await _reapOldChunks(key, manifest);
    return await _reapRecord(key) == _Removal.done;
  }

  /// Runs [work] unawaited. [dispose] waits for it. A store error ends it
  /// quietly, and the owed removal stays for the next open.
  void _track(Future<Object?> work) {
    late final Future<void> done;
    done = work.then<void>(
      (_) {},
      onError: (Object error) {
        if (error is! StorageError) throw error;
      },
    );
    _finishing.add(done);
    unawaited(done.whenComplete(() => _finishing.remove(done)));
  }

  /// Ends one stream of [key]. The last one finishes what it held back, in the
  /// key's door. After [dispose] began the stores may be gone: the owed removal
  /// waits for the next open.
  void _unpin(String key) {
    if (!_pins.unpin(key) || !_pins.isOwed(key) || _closing) return;
    _track(_doors.run(key, () => _finishNow(key)));
  }

  /// Writes the copy of an old object into the current backend, only when no
  /// current object of the key exists. Where the backend cannot check that
  /// atomically, the caller's door is the only guard.
  Future<void> _writeIfAbsent(
    String key,
    Uint8List bytes,
    OldChunkObject manifest,
  ) async {
    final options = WriteOptions(
      contentType: manifest.contentType,
      metadata: manifest.metadata,
    );
    if (_current.capabilities.conditions) {
      await _current.write(
        key,
        bytes,
        WriteOptions(
          contentType: options.contentType,
          metadata: options.metadata,
          ifAbsent: true,
        ),
      );
      return;
    }
    if (await _current.head(key) != null) {
      throw PreconditionFailedError(key);
    }
    await _current.write(key, bytes, options);
  }

  Future<void> _drain() async {
    if (_draining) return;
    _draining = true;
    _sliceStart = systemClock.monotonic();
    var left = 0;
    try {
      final skipped = <String>{};
      while (!_closing) {
        final found = await _oldKeys('');
        final keys = {...found.live, ...found.removed}.toList()..sort();
        final pending = [
          for (final key in keys)
            if (!skipped.contains(key) &&
                !(_sameStore &&
                    _isReservedKey(key) &&
                    found.live.contains(key)))
              key,
        ];
        if (pending.isEmpty) break;
        if (!_loggedRun) {
          _loggedRun = true;
          chunkedUpgradeRungLog.add('chunked');
        }
        var progressed = false;
        for (final key in pending) {
          if (_closing) break;
          if (skipped.contains(key)) continue;
          try {
            final answer = await _doors.run(key, () => _drainKey(key));
            if (answer == _Move.oldLeft) {
              // The copy stands and its old side waits: not tried again here.
              skipped.add(key);
              _moved++;
            } else if (answer == _Move.moved) {
              _moved++;
              progressed = true;
            } else if (answer == _Move.gone) {
              progressed = true;
            }
          } on StorageFullError {
            skipped.add(key);
          } on CorruptedObjectError {
            skipped.add(key);
            left++;
          } on ObjectNotFoundError {
            // Another instance moved or removed it.
          } on StorageError {
            return;
          }
          await _breathe();
        }
        if (!progressed) break;
      }
    } on StorageError {
      // The next open drains what is left.
    } finally {
      _draining = false;
      if (_moved > 0 || left > 0) {
        final tail = left > 0 ? '; $left could not be moved' : '';
        _onNotice?.call(
          'this store held objects in an older layout; $_moved were moved$tail',
        );
      }
    }
  }

  /// The drain's work on [key], in its door: a live manifest moves, and a key
  /// with only a removal record is finished.
  Future<_Move> _drainKey(String key) async {
    if (await _oldManifest(key) != null) return _moveNow(key);
    return await _finishNow(key) ? _Move.gone : _Move.stale;
  }

  // ── StorageBackend ──────────────────────────────────────────────────

  void _checkWriteConditions(String key, WriteOptions options) {
    if (_current.capabilities.conditions) {
      checkConditionsExclusive(options);
    } else {
      refuseWriteConditions(key, options, runtimeType.toString());
    }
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

  /// Refuses [key] when an object lies above it or below it, whether or not [key]
  /// itself holds an object. A store this layer wrote never holds such a pair, so
  /// the check costs nothing there; an old chunk store can hold one (its chunk layer
  /// keeps each key's records under the key's own name), and an overwrite of the
  /// lower key must be refused too.
  Future<void> _requireFreeKey(String key) async {
    final segments = key.split('/');
    for (var i = 1; i < segments.length; i++) {
      final ancestor = segments.sublist(0, i).join('/');
      if (await _visibleInfo(ancestor) != null) {
        throw KeyConflictError(key, conflictsWith: ancestor);
      }
    }
    final below = await _visibleKeys('$key/');
    if (below.isNotEmpty) {
      throw KeyConflictError(key, conflictsWith: below.first);
    }
  }

  /// The old side of [key] after a write of its current object. A store error
  /// leaves it beside the current object, which reads prefer.
  ///
  /// With no old object left, one store reclaims the chunks the old layout's
  /// write reclaimed: when chunk 0 of generation 0 is there, all chunks under
  /// the key.
  Future<void> _finishAfterCommit(String key) async {
    try {
      await _markOld(key);
      if (await _reapRecord(key) != _Removal.done) return;
      if (_sameStore) await _reapOrphans(key);
    } on StorageError {
      // The commit stands. A record or an old side left here waits for the
      // next try.
    }
  }

  /// The chunks under [key] that no manifest and no record names: removed only
  /// in one store, and never under a pin.
  Future<void> _reapOrphans(String key) async {
    if (_pins.isPinned(key)) return;
    if (!await _old.exists(_reader.chunkKey(key, 0, 0))) return;
    await _reader.reapChunks(_old, key);
  }

  @override
  Future<void> write(
    String key,
    Uint8List bytes, [
    WriteOptions options = const WriteOptions(),
  ]) async {
    checkNotDisposed();
    await _doors.run(key, () => _writeNow(key, bytes, options));
  }

  Future<void> _writeNow(
    String key,
    Uint8List bytes,
    WriteOptions options,
  ) async {
    await _checkReservedWrite(key);
    _checkWriteConditions(key, options);
    final info = await _visibleInfo(key);
    _checkCaller(
      key,
      info,
      ifAbsent: options.ifAbsent,
      ifMatch: options.ifMatch,
    );
    if (_sameStore && _isReservedKey(key)) {
      await _writeOldObject(key, bytes, options, await _oldManifest(key));
      return;
    }
    await _requireFreeKey(key);
    await _current.write(
      key,
      bytes,
      WriteOptions(
        encrypt: options.encrypt,
        encryptionKey: options.encryptionKey,
        contentType: options.contentType,
        metadata: options.metadata,
        agedFrom: options.agedFrom,
      ),
    );
    await _finishAfterCommit(key);
  }

  @override
  Future<void> writeStream(
    String key,
    Stream<List<int>> byteStream, [
    WriteOptions options = const WriteOptions(),
  ]) async {
    checkNotDisposed();
    if (_sameStore && _isReservedKey(key)) {
      final bytes = await _collect(byteStream, options);
      await _doors.run(key, () => _writeNow(key, bytes, options));
      return;
    }
    final store = await _doors.run(key, () => _openStream(key, options));
    await _commitStream(key, byteStream, options, store);
    await _doors.run(key, () => _finishAfterCommit(key));
  }

  /// A streamed write in the key's door, for a copy, which the caller does not
  /// pace and which holds both doors already.
  Future<void> _writeStreamNow(
    String key,
    Stream<List<int>> byteStream,
    WriteOptions options,
  ) async {
    if (_sameStore && _isReservedKey(key)) {
      await _writeNow(key, await _collect(byteStream, options), options);
      return;
    }
    final store = await _openStream(key, options);
    await _commitStream(key, byteStream, options, store);
    await _finishAfterCommit(key);
  }

  Future<Uint8List> _collect(
    Stream<List<int>> byteStream,
    WriteOptions options,
  ) async {
    final builder = BytesBuilder(copy: false);
    await for (final chunk in byteStream) {
      builder.add(chunk);
      options.onProgress?.call(builder.length, null);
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
    final info = await _visibleInfo(key);
    _checkCaller(
      key,
      info,
      ifAbsent: options.ifAbsent,
      ifMatch: options.ifMatch,
    );
    await _requireFreeKey(key);
    var ifMatch = options.ifMatch;
    var ifAbsent = options.ifAbsent;
    if (await _currentVisible(key) == null && await _oldManifest(key) != null) {
      var moved = false;
      try {
        final answer = await _moveNow(key);
        if (answer == _Move.cannotMove) {
          throw KeyConflictError(key, conflictsWith: key);
        }
        moved = answer == _Move.moved || answer == _Move.oldLeft;
      } on CorruptedObjectError {
        moved = false;
      } on StorageFullError {
        moved = false;
      }
      if (moved) {
        if (ifMatch != null) {
          final copy = await _current.head(key);
          if (copy == null) {
            throw PreconditionFailedError(key, expected: ifMatch);
          }
          ifMatch = copy.etag;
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

  /// Streams [byteStream] into the current store under [store], then ends the
  /// key's streaming hold. A condition the store refuses names the caller's
  /// `ifMatch`.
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

  /// Runs [read] outside the key's door, so a read never waits for a move. A
  /// read of an old object can find its records removed by a move that
  /// finished after the read chose them: the copy is then in the current
  /// backend. Such a failure runs [read] once more under the door, where no move
  /// of the key is in flight, and that answer stands.
  Future<T> _optimistic<T>(String key, Future<T> Function() read) async {
    try {
      return await read();
    } on ObjectNotFoundError {
      return _doors.run(key, read);
    } on CorruptedObjectError {
      return _doors.run(key, read);
    }
  }

  @override
  Future<Uint8List> read(String key) async {
    checkNotDisposed();
    return _optimistic(key, () => _readNow(key));
  }

  Future<Uint8List> _readNow(String key) async {
    final currentInfo = await _current.head(key);
    if (currentInfo != null && !await _isHiddenRecord(key)) {
      return _current.read(key);
    }
    final manifest = await _oldManifest(key);
    if (manifest == null) throw ObjectNotFoundError(key);
    await debugBeforeOldRead?.call(key);
    return _oldRead(key, manifest);
  }

  /// A stream that has yielded nothing when the old records vanish is read
  /// again under the door, once, as [read] is. A stream that has yielded a
  /// byte cannot start again, so its failure reaches the caller.
  @override
  Stream<List<int>> readStream(String key) async* {
    checkNotDisposed();
    var yielded = false;
    try {
      await for (final chunk in _readStreamNow(key)) {
        yielded = true;
        yield chunk;
      }
    } on ObjectNotFoundError catch (error, stack) {
      if (yielded) Error.throwWithStackTrace(error, stack);
      yield await _doors.run(key, () => _readNow(key));
    } on CorruptedObjectError catch (error, stack) {
      if (yielded) Error.throwWithStackTrace(error, stack);
      yield await _doors.run(key, () => _readNow(key));
    }
  }

  /// Pins the key before its current head is read, so a move that lands after
  /// the head leaves the old chunks standing until this stream ends.
  Stream<List<int>> _readStreamNow(String key) async* {
    _pins.pin(key);
    var pinned = true;
    void unpin() {
      if (!pinned) return;
      pinned = false;
      _unpin(key);
    }

    try {
      final currentInfo = await _current.head(key);
      if (currentInfo != null && !await _isHiddenRecord(key)) {
        unpin();
        yield* _current.readStream(key);
        return;
      }
      final manifest = await _oldManifest(key);
      if (manifest == null) {
        unpin();
        if (await _current.head(key) == null) throw ObjectNotFoundError(key);
        yield* _current.readStream(key);
        return;
      }
      yield* _reader.body(_old, manifest);
    } finally {
      unpin();
    }
  }

  @override
  Future<Uint8List> readRange(
    String key, {
    required int start,
    required int length,
  }) async {
    checkNotDisposed();
    return _optimistic(
      key,
      () => _readRangeNow(key, start: start, length: length),
    );
  }

  Future<Uint8List> _readRangeNow(
    String key, {
    required int start,
    required int length,
  }) async {
    final currentInfo = await _current.head(key);
    if (currentInfo != null && !await _isHiddenRecord(key)) {
      return _current.readRange(key, start: start, length: length);
    }
    final manifest = await _oldManifest(key);
    if (manifest == null) throw ObjectNotFoundError(key);
    return _oldReadRange(key, manifest, start, length);
  }

  @override
  Future<ObjectInfo?> head(String key) async {
    checkNotDisposed();
    return _visibleInfo(key);
  }

  @override
  Future<bool> exists(String key) async {
    checkNotDisposed();
    return await head(key) != null;
  }

  @override
  Future<void> delete(String key, {String? ifMatch}) async {
    checkNotDisposed();
    await _doors.run(key, () => _deleteNow(key, ifMatch));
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
      } on _ManifestMoved {
        if (ifMatch != null || attempt == 3) {
          throw PreconditionFailedError(key, expected: ifMatch);
        }
      }
    }
  }

  Future<void> _deleteOnce(String key, String? ifMatch) async {
    final info = await _visibleInfo(key);
    if (info == null) {
      if (ifMatch != null) {
        throw PreconditionFailedError(key, expected: ifMatch);
      }
      await _finishAfterCommit(key);
      return;
    }
    if (ifMatch != null && info.etag != ifMatch) {
      throw PreconditionFailedError(key, expected: ifMatch, actual: info.etag);
    }
    final currentInfo = await _current.head(key);
    final stored = currentInfo != null && !await _isHiddenRecord(key);
    // Step 1 comes first: a stale manifest is gone before the current object.
    // A rewrite of the manifest since the read fails it, and the call reads
    // again.
    try {
      await _markOld(key);
    } on PreconditionFailedError {
      throw const _ManifestMoved();
    }
    if (currentInfo != null && stored) {
      await _current.delete(
        key,
        ifMatch: ifMatch != null && _current.capabilities.conditions
            ? currentInfo.etag
            : null,
      );
    }
    await _finishAfterCommit(key);
  }

  @override
  Future<void> deletePrefix(String prefix) async {
    checkNotDisposed();
    final keys = await _visibleKeys(prefix);
    for (final key in keys) {
      await delete(key);
    }
  }

  @override
  Future<ListPage> listPage(
    String prefix, {
    String? cursor,
    required int limit,
    bool withInfo = false,
  }) async {
    checkNotDisposed();
    validatePageLimit(limit);
    final after = cursorKey(cursor, 'u', prefix);
    final all = await _visibleKeys(prefix);
    final rest = [
      for (final key in all)
        if (after == null || key.compareTo(after) > 0) key,
    ];
    final page = rest.take(limit).toList();
    final entries = <ObjectEntry>[];
    for (final key in page) {
      final info = await _visibleInfo(key);
      if (info == null) continue;
      entries.add(
        ObjectEntry(
          key: key,
          storedBytes: info.storedBytes,
          lastModified: info.lastModified,
          info: withInfo ? info : null,
        ),
      );
    }
    return ListPage(
      entries: entries,
      cursor: rest.length > page.length ? 'u${page.last}' : null,
    );
  }

  @override
  Stream<ObjectEntry> walk(String prefix, {bool withInfo = false}) async* {
    checkNotDisposed();
    String? cursor;
    do {
      final page = await listPage(
        prefix,
        cursor: cursor,
        limit: 1000,
        withInfo: withInfo,
      );
      for (final entry in page.entries) {
        yield entry;
      }
      cursor = page.cursor;
    } while (cursor != null);
  }

  @override
  Future<void> copy(String sourceKey, String destKey) async {
    checkNotDisposed();
    await _doors.runAll([
      sourceKey,
      destKey,
    ], () => _copyNow(sourceKey, destKey));
  }

  Future<void> _copyNow(String sourceKey, String destKey) async {
    await _checkReservedWrite(destKey);
    final info = await _visibleInfo(sourceKey);
    if (info == null) throw ObjectNotFoundError(sourceKey);
    await _writeStreamNow(
      destKey,
      _readStreamNow(sourceKey),
      WriteOptions(contentType: info.contentType, metadata: info.metadata),
    );
  }

  @override
  Future<void> replaceMetadata(
    String key, {
    String? contentType,
    Map<String, String> metadata = const {},
    String? ifMatch,
  }) async {
    checkNotDisposed();
    await _doors.run(
      key,
      () => _replaceMetadataNow(
        key,
        contentType: contentType,
        metadata: metadata,
        ifMatch: ifMatch,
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
    final info = await _visibleInfo(key);
    if (info == null) throw ObjectNotFoundError(key);
    if (ifMatch != null && info.etag != ifMatch) {
      throw PreconditionFailedError(key, expected: ifMatch, actual: info.etag);
    }
    if (_sameStore && _isReservedKey(key)) {
      final manifest = await _oldManifest(key);
      if (manifest != null) {
        final bytes = await _oldRead(key, manifest);
        await _writeOldObject(
          key,
          bytes,
          WriteOptions(contentType: contentType, metadata: metadata),
          manifest,
        );
        return;
      }
    }
    final currentInfo = await _current.head(key);
    if (currentInfo == null || await _isHiddenRecord(key)) {
      var answer = await _moveNow(key);
      for (var attempt = 2; answer == _Move.stale && attempt <= 3; attempt++) {
        answer = await _moveNow(key);
      }
      if (answer == _Move.stale) {
        throw WriteError(key, cause: 'the object changed on every try');
      }
      if (answer == _Move.cannotMove) {
        // The object stays in the old layout, where it takes the new metadata
        // and stays readable.
        final manifest = await _oldManifest(key);
        if (manifest == null) throw ObjectNotFoundError(key);
        final bytes = await _oldRead(key, manifest);
        await _writeOldObject(
          key,
          bytes,
          WriteOptions(contentType: contentType, metadata: metadata),
          manifest,
        );
        return;
      }
    }
    final landed = ifMatch == null ? null : await _current.head(key);
    await _current.replaceMetadata(
      key,
      contentType: contentType,
      metadata: metadata,
      ifMatch: ifMatch != null && _current.capabilities.conditions
          ? landed?.etag
          : null,
    );
  }

  @override
  Future<void> dispose() async {
    _closing = true;
    await _drainFuture;
    await Future.wait(_finishing.toList());
    markDisposed();
  }
}

/// What a move of one key answered.
enum _Move { moved, oldLeft, gone, stale, cannotMove }

/// What a removal of one key's record answered.
enum _Removal { done, left }

/// The manifest changed between a delete's read and its step 1.
final class _ManifestMoved implements Exception {
  const _ManifestMoved();
}

/// The sweeper this upgrade offers as `capabilities.leftovers`.
final class _UpgradeLeftovers implements LeftoverSweeper {
  _UpgradeLeftovers(this._upgrade);

  final ChunkedBackendUpgrade _upgrade;

  @override
  Future<void> sweep({DateTime? deletionNow}) async {
    await _upgrade._drainFuture;
    await _upgrade._current.capabilities.leftovers?.sweep(
      deletionNow: deletionNow,
    );
  }
}

/// The names of the upgrade's rungs that ran in this process, in order.
@visibleForTesting
final List<String> chunkedUpgradeRungLog = [];

/// Completes when the upgrade's first drain run has finished. Only the tests
/// call it, through this library's src path.
@visibleForTesting
Future<void> chunkedBackendUpgradeDrained(ChunkedBackendUpgrade upgrade) =>
    upgrade._drainFuture;
