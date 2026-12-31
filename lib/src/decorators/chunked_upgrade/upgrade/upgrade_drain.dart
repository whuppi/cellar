import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/contract/object_info.dart';
import 'package:cellar/src/contract/storage_backend.dart';
import 'package:cellar/src/contract/storage_notice.dart';
import 'package:cellar/src/contract/write_options.dart';
import 'package:cellar/src/decorators/chunked_upgrade/chunked_key_holds.dart';
import 'package:cellar/src/decorators/chunked_upgrade/chunked_old_objects.dart';
import 'package:cellar/src/decorators/chunked_upgrade/chunked_pins.dart';
import 'package:cellar/src/decorators/chunked_upgrade/upgrade/key_changes.dart';
import 'package:cellar/src/decorators/chunked_upgrade/upgrade/old_side.dart';
import 'package:cellar/src/foundation/bytes_in_turns.dart';
import 'package:cellar/src/foundation/callbacks.dart';
import 'package:cellar/src/foundation/crc32.dart';
import 'package:cellar/src/foundation/event_loop/loop_share.dart';
import 'package:cellar/src/foundation/key_queue.dart';
import 'package:cellar/src/foundation/sort_in_turns.dart';
import 'package:cellar/src/rules/reserved_metadata.dart' show metaCarriedEtag;
import 'package:meta/meta.dart';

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
Future<void> Function(String key)? debugBeforeOldRead;

/// Test hook: awaited by the drain after it has written a key's removal record
/// and before the record's chunks are removed. Null outside tests.
@visibleForTesting
Future<void> Function(String key)? debugAfterRemovalRecord;

/// What a move of one key answered.
enum Move {
  /// The current store has the key's object, or there is none, and no old
  /// record is left.
  moved,

  /// The current store has the key's object; some old records are left for
  /// later.
  oldLeft,

  /// Only the record of a removal was at the key, and it is finished.
  gone,

  /// The old object changed while it was read, or a removal could not be
  /// finished: the key is asked again.
  stale,

  /// The current store cannot hold the key: it shares a name with another, or
  /// has the shape of an old record.
  cannotMove,

  /// Another instance holds the key now.
  busy,

  /// This instance has a streamed write of the key open over a store without
  /// conditions (see [UpgradeDrain.openFill]).
  writing,
}

/// What a check of a move's copy found.
enum _Copy {
  /// Its bytes are the old object's.
  whole,

  /// They are not, and the copy is deleted.
  deleted,

  /// They are not, and another write has replaced the copy since.
  replaced,
}

/// The manifest changed between a delete's read and its step 1.
final class ManifestMoved implements Exception {
  /// The old object is gone from its key.
  const ManifestMoved();
}

/// The names of the upgrade's rungs that ran in this process, in order.
@visibleForTesting
final List<String> chunkedUpgradeRungLog = [];

/// Moves the old objects into the current store, one key at a time.
final class UpgradeDrain {
  /// Made once by the backend, after the parts it works with.
  UpgradeDrain({
    required this._alone,
    required this._oldSide,
    required this._current,
    required this._pins,
    required this._finishing,
    required this._holds,
    required this._doors,
    required this._onNotice,
  });
  final KeyChanges _alone;
  final OldSide _oldSide;
  final StorageBackend _current;
  final OldPins _pins;
  final Set<Future<void>> _finishing;
  final ChunkedKeyHolds _holds;
  final KeyQueue _doors;
  final void Function(StorageNotice notice)? _onNotice;

  /// The drain that runs, or the last one. An error that is no storage error ends
  /// it: whoever waits for it then gets the error, or the zone when nobody does,
  /// and a later wait has nothing to hear.
  Future<void> running = Future<void>.value();
  bool _draining = false;

  /// Whether the upgrade is being disposed: no new move starts.
  bool closing = false;
  bool _loggedRun = false;
  bool _unsafeNoticed = false;

  /// Whether a key was left because it was busy.
  bool drainSkipped = false;
  int _moved = 0;

  /// What the last notice said was left old: a later run that moves nothing and
  /// leaves the same does not say it again.
  ({int left, int busy, int writing}) _told = (left: 0, busy: 0, writing: 0);

  /// How many streamed writes of each key this instance has open, over a store
  /// that checks no conditions; empty over any other.
  final Map<String, int> _filling = {};

  /// Says that a streamed write of [key] fills from now on; the caller holds
  /// the key's door. Over a store without conditions a move cannot tell its own
  /// copy from the object such a write commits, so it leaves the key until
  /// [closeFill].
  void openFill(String key) {
    if (_current.capabilities.conditions) return;
    _filling[key] = (_filling[key] ?? 0) + 1;
  }

  /// Says that one streamed write of [key] committed or failed.
  void closeFill(String key) {
    final left = (_filling[key] ?? 0) - 1;
    if (left > 0) {
      _filling[key] = left;
    } else {
      _filling.remove(key);
    }
  }

  /// Moves one old object to the current backend, checks the copy, and removes
  /// its old side. The caller holds the key's door.
  ///
  /// A streamed write holds no door while it fills and commits, so it can land
  /// at any moment of the move. The copy is written only when no current object
  /// exists, and it is checked and undone only as the version this move wrote.
  /// A newer object at the key stands, and makes the old side garbage.
  Future<Move> moveNow(String key) async {
    if (_oldSide.sameStore && _oldSide.isReservedKey(key)) {
      return Move.cannotMove;
    }
    final manifest = await _oldSide.oldManifest(key);
    if (manifest == null) return Move.moved;
    final existing = await _current.head(key);
    if (existing != null && !await _oldSide.isHiddenRecord(key)) {
      final settled = await _settleExisting(key, manifest, existing);
      if (settled != null) return settled;
    }
    if (_filling.containsKey(key)) return Move.writing;
    final read = await _oldSide.oldManifest(key);
    if (read == null) return Move.moved;
    if (read.generation != manifest.generation) return Move.stale;
    await _oldSide.refuseUncounted(key, read);
    await debugBeforeMoveWrite?.call(key);
    final copied = await _streamCopy(key, manifest);
    if (copied != null) return copied;
    await debugAfterMoveWrite?.call(key);
    return _retireAfterCopy(key);
  }

  /// What becomes of the old object [manifest] beside [existing], the current
  /// object of [key].
  ///
  /// An object without the old object's etag is a user's write, and the old
  /// side is garbage. One that carries it is a move's own copy, left by a crash
  /// before the old side went, and nothing says that its bytes were checked:
  /// they are compared with the old object's before the old side goes. A copy
  /// that does not match is deleted and the answer is null: the key moves
  /// again.
  Future<Move?> _settleExisting(
    String key,
    OldChunkObject manifest,
    ObjectInfo existing,
  ) async {
    if (existing.metadata[metaCarriedEtag] != _oldSide.oldEtag(manifest)) {
      return _retireAfterCopy(key);
    }
    if (_filling.containsKey(key)) return Move.writing;
    final sent = await _sumOf(_oldSide.oldBody(manifest));
    return switch (await _checkCopy(key, existing, sent.size, sent.crc)) {
      _Copy.whole => _retireAfterCopy(key),
      _Copy.deleted => null,
      _Copy.replaced => _afterReplaced(key),
    };
  }

  /// Whether the current object of [key] holds the bytes of its old object;
  /// true when no old object is left. It changes nothing.
  Future<bool> copyMatches(String key) async {
    final manifest = await _oldSide.oldManifest(key);
    if (manifest == null) return true;
    final sent = await _sumOf(_oldSide.oldBody(manifest));
    return _currentIs(key, sent.size, sent.crc);
  }

  /// The length and the CRC-32 of [body].
  Future<({int size, int crc})> _sumOf(Stream<List<int>> body) async {
    final crc = Crc32();
    var size = 0;
    await for (final piece in body) {
      await addInTurns(
        crc,
        piece is Uint8List ? piece : Uint8List.fromList(piece),
      );
      size += piece.length;
    }
    return (size: size, crc: crc.value);
  }

  /// Whether the current object of [key] reads as [size] bytes with [crc].
  Future<bool> _currentIs(String key, int size, int crc) async {
    try {
      return await _sumOf(_current.readStream(key)) == (size: size, crc: crc);
    } on CorruptedObjectError {
      return false;
    } on ObjectNotFoundError {
      return false;
    }
  }

  /// Reads [copy], the move's own object at [key], against the [size] and [crc]
  /// of the old object's bytes, and deletes it when it does not match, so the
  /// old object is the visible one.
  Future<_Copy> _checkCopy(
    String key,
    ObjectInfo copy,
    int size,
    int crc,
  ) async {
    if (await _currentIs(key, size, crc)) return _Copy.whole;
    // If this delete fails, the copy keeps the old object's etag, and the next
    // move of the key checks it again. A copy that a user's write replaced since
    // is no longer the version named here: the bytes that did not match were the
    // user's, or the bad copy is gone.
    try {
      await _current.delete(
        key,
        ifMatch: _current.capabilities.conditions ? copy.etag : null,
      );
    } on PreconditionFailedError {
      return _Copy.replaced;
    }
    return _Copy.deleted;
  }

  /// The answer of a move whose copy another write replaced.
  Future<Move> _afterReplaced(String key) async =>
      await _current.head(key) == null ? Move.stale : _retireAfterCopy(key);

  /// Streams the old object [manifest] into the current store, then checks the
  /// copy by a second stream of it against the bytes that were sent. Answers
  /// how a move that ended early went, or null when the copy stands and
  /// matches. The old manifest is read again after the last chunk, so a
  /// change to the object fails the write before the store commits it.
  Future<Move?> _streamCopy(String key, OldChunkObject manifest) async {
    final sent = Crc32();
    var sentBytes = 0;
    Move? changed;
    Object? oldFault;
    StackTrace? oldFaultStack;
    Stream<List<int>> source() async* {
      try {
        await for (final piece in _oldSide.oldBody(manifest)) {
          await addInTurns(sent, piece);
          sentBytes += piece.length;
          yield piece;
        }
      } on Object catch (error, stack) {
        oldFault = error;
        oldFaultStack = stack;
        Error.throwWithStackTrace(error, stack);
      }
      final again = await _oldSide.oldManifest(key);
      if (again == null) {
        changed = Move.moved;
        throw const ManifestMoved();
      }
      if (again.generation != manifest.generation) {
        changed = Move.stale;
        throw const ManifestMoved();
      }
    }

    try {
      await _writeStreamIfAbsent(key, source(), manifest);
    } on Object catch (error, stack) {
      if (changed case final answer?) return answer;
      final fault = oldFault;
      if (fault is ObjectNotFoundError) return Move.moved;
      if (fault != null) Error.throwWithStackTrace(fault, oldFaultStack!);
      if (error is PreconditionFailedError) {
        // A user wrote the current object meanwhile: the old side is stale.
        return _retireAfterCopy(key);
      }
      if (error is KeyConflictError || error is InvalidKeyError) {
        // The current store cannot hold the key beside an object above or below
        // it (a folder and an object cannot share a name), or creates no key
        // with a segment of that name. The object stays in
        // the old layout: the drain skips it, and a replaceMetadata of it writes
        // there.
        return Move.cannotMove;
      }
      Error.throwWithStackTrace(error, stack);
    }
    // Whatever is at the key now is changed only as the copy: a streamed write
    // may have replaced it.
    final copy = await _current.head(key);
    if (copy == null) return Move.stale;
    if (copy.metadata[metaCarriedEtag] != _oldSide.oldEtag(manifest)) {
      return _retireAfterCopy(key);
    }
    switch (await _checkCopy(key, copy, sentBytes, sent.value)) {
      case _Copy.whole:
        return null;
      case _Copy.replaced:
        return _afterReplaced(key);
      case _Copy.deleted:
        throw CorruptedObjectError(
          key,
          cause: 'the moved copy did not match the bytes read',
        );
    }
  }

  /// The old side of [key] after its copy stands: step 1, then steps 2 and 3
  /// unless a pin or a store error holds them. A store error at step 1 leaves
  /// the old object beside the copy, which reads prefer.
  Future<Move> _retireAfterCopy(String key) async {
    try {
      await _oldSide.markOld(key);
      await debugAfterRemovalRecord?.call(key);
      return await _oldSide.reapRecord(key) == Removal.done
          ? Move.moved
          : Move.oldLeft;
    } on StorageError {
      return Move.oldLeft;
    }
  }

  /// Finishes what [key] owes: the chunks a pin held back, and its removal
  /// record. Answers whether nothing is left. The caller holds the door.
  Future<bool> finishNow(String key) async {
    if (_pins.isPinned(key)) {
      _pins.owe(key);
      return false;
    }
    _pins.clearOwed(key);
    final manifest = await _oldSide.oldManifest(key);
    if (manifest != null) await _oldSide.reapOldChunks(key, manifest);
    return await _oldSide.reapRecord(key) == Removal.done;
  }

  /// Runs `work` unawaited. `dispose` waits for it. A store error ends it
  /// quietly, and the owed removal stays for the next open. Any other error is
  /// heard once, as [running] says.
  void track(Future<Object?> work) {
    late final Future<void> done;
    Future<void> finish() async {
      try {
        await work;
      } on StorageError {
        // The next open finishes the removal.
      } finally {
        _finishing.remove(done);
      }
    }

    done = finish();
    _finishing.add(done);
  }

  /// Streams the copy of an old object into the current backend, only when no
  /// current object of the key exists. Where the backend cannot check that
  /// atomically, the caller's door is the only guard.
  Future<void> _writeStreamIfAbsent(
    String key,
    Stream<List<int>> copy,
    OldChunkObject manifest,
  ) async {
    final options = WriteOptions(
      contentType: manifest.contentType,
      metadata: {
        ...manifest.metadata,
        metaCarriedEtag: _oldSide.oldEtag(manifest),
      },
    );
    if (_current.capabilities.conditions) {
      await _current.writeStream(
        key,
        copy,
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
    await _current.writeStream(key, copy, options);
  }

  /// Moves every old object, one key at a time.
  Future<void> run() async {
    if (_draining) return;
    _draining = true;
    _moved = 0;
    var left = 0;
    var busy = 0;
    var writing = 0;
    try {
      final skipped = <String>{};
      while (!closing) {
        final found = await _oldSide.oldKeys('');
        if (!_holds.offered &&
            (found.live.isNotEmpty || found.removed.isNotEmpty)) {
          _alone.unsafe = true;
        }
        // One that cannot be read moves nowhere now and holds up no other: it is
        // left to the next sweep or open.
        for (final key in found.unreadable) {
          if (!skipped.add(key)) continue;
          drainSkipped = true;
          left++;
        }
        final keys = await sortInTurns([
          ...found.live,
          ...found.removed,
        ], (a, b) => a.compareTo(b));
        final pending = <String>[];
        for (final (i, key) in keys.indexed) {
          if (!skipped.contains(key) &&
              !(_oldSide.sameStore &&
                  _oldSide.isReservedKey(key) &&
                  found.live.contains(key))) {
            pending.add(key);
          }
          if (LoopShare.dueAt(i) case final turn?) await turn;
        }
        if (pending.isEmpty) break;
        if (!_loggedRun) {
          _loggedRun = true;
          chunkedUpgradeRungLog.add('chunked');
        }
        var progressed = false;
        for (final key in pending) {
          if (closing) break;
          if (skipped.contains(key)) continue;
          try {
            final answer = await _doors.run(key, () => _drainKey(key));
            if (answer == Move.busy) {
              // Another hold of the key is in the way: this run leaves it, and
              // the next sweep or open tries it again. No spin.
              skipped.add(key);
              drainSkipped = true;
              busy++;
            } else if (answer == Move.writing) {
              // The open write replaces the old object, or fails and leaves it
              // to the next sweep or open.
              skipped.add(key);
              drainSkipped = true;
              writing++;
            } else if (answer == Move.oldLeft) {
              // The copy stands and its old side waits: not tried again here,
              // but the next sweep or open does.
              skipped.add(key);
              drainSkipped = true;
              _moved++;
            } else if (answer == Move.moved) {
              _moved++;
              progressed = true;
            } else if (answer == Move.gone) {
              progressed = true;
            }
          } on StorageFullError {
            skipped.add(key);
            drainSkipped = true;
            left++;
          } on CorruptedObjectError {
            skipped.add(key);
            left++;
          } on ObjectNotFoundError {
            // Another instance moved or removed it.
          } on StorageError {
            return;
          }
          if (LoopShare.due() case final turn?) await turn;
        }
        if (!progressed) break;
      }
    } on StorageError {
      // The next open drains what is left.
    } on Object catch (error, stack) {
      running = Future<void>.value();
      drainSkipped = true;
      Error.throwWithStackTrace(error, stack);
    } finally {
      _draining = false;
      final unsafe = _alone.unsafe && !_unsafeNoticed;
      if (unsafe) _unsafeNoticed = true;
      final stays = (left: left, busy: busy, writing: writing);
      final news = (left > 0 || busy > 0 || writing > 0) && stays != _told;
      _told = stays;
      if (_moved > 0 || news || unsafe) {
        final held =
            '$busy were held by another instance and are left to it or to a '
            'later open';
        final written =
            '$writing are being written now and are left to that write or to a '
            'later open';
        final waiting = [
          if (busy > 0) held,
          if (writing > 0) written,
        ].join('; ');
        final tail = left > 0 ? '; $left could not be moved' : '';
        final text = _moved == 0 && left == 0 && waiting.isNotEmpty
            ? 'this store holds objects in an older layout; $waiting'
            : 'this store held objects in an older layout; $_moved were moved'
                  '$tail${waiting.isEmpty ? '' : '; $waiting'}';
        final lockNote = unsafe
            ? '. This backend has no key locks: another instance on this store '
                  'is not kept out while old objects remain, so keep one '
                  'instance open until the store has no old objects'
            : '';
        tell(() => _onNotice?.call(StorageNotice('$text$lockNote')));
      }
    }
  }

  /// Runs the drain again when an earlier run skipped or put something off. A
  /// run in progress is the one waited for, whoever started it.
  Future<void> again() {
    if (_draining || closing) return running;
    if (!drainSkipped && !_pins.anyOwed) return Future<void>.value();
    drainSkipped = false;
    return running = run();
  }

  /// The drain's work on [key]: a live manifest moves, and a key with only a
  /// removal record is finished. Answers busy when the key's change lock is
  /// held by another instance, and writing when the object has to move while a
  /// streamed write of it is open here over a store without conditions; the key
  /// then waits for the next run.
  Future<Move> _drainKey(String key) async {
    final answer = await _alone.aloneNoWait(key, () => _drainInner(key));
    return answer ?? Move.busy;
  }

  Future<Move> _drainInner(String key) async {
    final manifest = await _oldSide.oldManifest(key);
    if (manifest != null) {
      // The name is the application's own in this object: the copy would
      // write the drain's etag over it. The object stays in the old layout.
      if (manifest.metadata.containsKey(metaCarriedEtag)) {
        return Move.cannotMove;
      }
      return moveNow(key);
    }
    return await finishNow(key) ? Move.gone : Move.stale;
  }

  /// The old side of [key] after a write of its current object. A store error
  /// leaves it beside the current object, which reads prefer.
  ///
  /// With no old object left, one store reclaims the chunks the old layout's
  /// write reclaimed: when chunk 0 of generation 0 is there, all chunks under
  /// the key.
  Future<void> finishAfterCommit(String key) async {
    try {
      await _oldSide.markOld(key);
      if (await _oldSide.reapRecord(key) != Removal.done) return;
      if (_oldSide.sameStore) await _oldSide.reapOrphans(key);
    } on StorageError {
      // The commit stands. A record or an old side left here waits for the
      // next sweep or open.
      drainSkipped = true;
    }
  }
}
