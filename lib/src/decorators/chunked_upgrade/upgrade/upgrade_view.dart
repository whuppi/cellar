import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/contract/key_locks.dart';
import 'package:cellar/src/contract/list_page.dart';
import 'package:cellar/src/contract/object_info.dart';
import 'package:cellar/src/contract/storage_backend.dart';
import 'package:cellar/src/decorators/chunked_upgrade/chunked_key_holds.dart';
import 'package:cellar/src/decorators/chunked_upgrade/chunked_old_objects.dart';
import 'package:cellar/src/decorators/chunked_upgrade/chunked_pins.dart';
import 'package:cellar/src/decorators/chunked_upgrade/upgrade/key_changes.dart';
import 'package:cellar/src/decorators/chunked_upgrade/upgrade/old_side.dart';
import 'package:cellar/src/decorators/chunked_upgrade/upgrade/upgrade_drain.dart';
import 'package:cellar/src/decorators/chunked_upgrade/upgrade/upgrade_writes.dart';
import 'package:cellar/src/foundation/event_loop/loop_share.dart';
import 'package:cellar/src/foundation/key_queue.dart';
import 'package:cellar/src/foundation/sort_in_turns.dart';

/// A read opened under its pin: the object's info, its body, the old manifest
/// the body reads when the object is an old one (null for a current object),
/// and [end], which gives the pin back once.
final class OpenedObject {
  /// A read of [info], which [end] closes.
  OpenedObject(this.info, this.openBody, this.manifest, this.end);

  /// What a caller sees of the object.
  final ObjectInfo info;

  /// Opens the body when it is read: a store may open what it reads at once.
  final Stream<List<int>> Function() openBody;

  /// The old object the body is read from, or null for a current one.
  final OldChunkObject? manifest;

  /// Gives the pin back, once.
  final Future<void> Function() end;

  /// Whether the shared pin was not taken because the store's lock failed: the
  /// read then may start again, since another instance can have moved the
  /// object meanwhile.
  bool unlocked = false;
}

/// What a caller sees: the objects of both layouts as one store.
final class UpgradeView {
  /// Made once by the backend, after the parts it works with.
  UpgradeView({
    required this._alone,
    required this._drain,
    required this._oldSide,
    required this._current,
    required this._pins,
    required this._doors,
    required this.checkNotDisposed,
    required this._holds,
  });
  final KeyChanges _alone;
  final UpgradeDrain _drain;
  final OldSide _oldSide;
  final StorageBackend _current;
  final OldPins _pins;
  final KeyQueue _doors;

  /// Throws a [StateError] once the backend is disposed.
  final void Function() checkNotDisposed;
  final ChunkedKeyHolds _holds;

  /// The object at [key] in the current store, unless it is a record of the old
  /// layout.
  Future<ObjectInfo?> currentVisible(String key) async {
    try {
      final info = await _current.head(key);
      return info != null && !await _oldSide.isHiddenRecord(key) ? info : null;
    } on StorageError catch (error, stack) {
      if (!isUnreadableInfo(error)) Error.throwWithStackTrace(error, stack);
      if (await _oldSide.isHiddenRecord(key)) return null;
      Error.throwWithStackTrace(error, stack);
    }
  }

  /// What a caller sees under [key]: its information, or why the object there
  /// cannot be read, or neither when there is none. An unreadable object is the
  /// object of the key all the same: a delete removes it and a write with no
  /// condition replaces it.
  Future<({ObjectInfo? info, StorageError? damage})> standing(
    String key,
  ) async {
    try {
      return (info: await visibleInfo(key), damage: null);
    } on StorageError catch (error, stack) {
      if (!isUnreadableInfo(error)) Error.throwWithStackTrace(error, stack);
      return (info: null, damage: error);
    }
  }

  /// Whether an object stands at [key], one that cannot be read included.
  Future<bool> exists(String key) async {
    final (:info, :damage) = await standing(key);
    return info != null || damage != null;
  }

  /// The object a caller sees under [key], or null. Absence is read twice: a
  /// move copies before it removes the old records, so the second read of
  /// current sees a copy that a first read missed.
  Future<ObjectInfo?> visibleInfo(String key) async {
    final currentInfo = await currentVisible(key);
    if (currentInfo != null) return currentInfo;
    final old = await _oldSide.oldManifest(key);
    if (old != null) return _oldSide.oldInfo(key, old);
    return currentVisible(key);
  }

  /// The keys under [prefix]: the old layer is listed first, the current layer
  /// second, and the two are joined. Invariant: a move writes the current copy
  /// before it removes the old records, and only moves old to current. A key
  /// that is not in the old pass has therefore moved before that pass, so the
  /// current pass, which starts later, sees it. A key is never missed.
  Future<List<String>> visibleKeys(String prefix) async =>
      (await _visibleEntries(prefix)).keys;

  /// [visibleKeys] in their order, and for each of them the entry the current
  /// store listed it by, or null for one that only the old layer has.
  Future<({List<String> keys, Map<String, ObjectEntry?> listed})>
  _visibleEntries(String prefix) async {
    final old = await _oldSide.oldKeys(prefix);
    final found = <String, ObjectEntry?>{};
    for (final (i, key) in [...old.live, ...old.unreadable].indexed) {
      found[key] = null;
      if (LoopShare.dueAt(i) case final turn?) await turn;
    }
    var met = 0;
    await for (final entry in _current.walk(prefix)) {
      if (LoopShare.dueAt(met++) case final turn?) await turn;
      if (!await _oldSide.isHiddenRecord(entry.key)) found[entry.key] = entry;
    }
    final keys = await sortInTurns(
      found.keys.toList(),
      (a, b) => a.compareTo(b),
    );
    return (keys: keys, listed: found);
  }

  /// Ends one stream of [key] and gives back its shared pin. When it was the
  /// key's last stream, the key's removal is finished if a record stands there,
  /// whoever wrote it, and every key this instance put off is tried again. Each
  /// try runs in its key's door and never waits for a lock. After `dispose`
  /// began the stores may be gone: the owed removals wait for the next open.
  Future<void> _endPin(
    String key,
    KeyLock? hold, {
    required bool served,
  }) async {
    final last = _pins.unpin(key);
    await hold?.release();
    if (!last || _drain.closing) return;
    if (!served && !_pins.isOwed(key)) return;

    _drain.track(
      _doors.run(
        key,
        () => _alone.aloneNoWait(key, () => _drain.finishNow(key)),
      ),
    );
    for (final other in _pins.owedKeys) {
      if (other == key) continue;
      _drain.track(
        _doors.run(
          other,
          () => _alone.aloneNoWait(other, () => _drain.finishNow(other)),
        ),
      );
    }
  }

  /// Refuses [key] when an object lies above it or below it, whether or not
  /// [key] itself holds an object. A store this layer wrote never holds such a
  /// pair, so the check costs nothing there; an old chunk store can hold one
  /// (its chunk layer keeps each key's records under the key's own name), and
  /// an overwrite of the lower key must be refused too.
  Future<void> requireFreeKey(String key) async {
    final segments = key.split('/');
    for (var i = 1; i < segments.length; i++) {
      final ancestor = segments.sublist(0, i).join('/');
      if (await exists(ancestor)) {
        throw KeyConflictError(key, conflictsWith: ancestor);
      }
    }
    final below = await visibleKeys('$key/');
    if (below.isNotEmpty) {
      throw KeyConflictError(key, conflictsWith: below.first);
    }
  }

  /// What `ChunkedBackendUpgrade.read` does.
  Future<Uint8List> read(String key) async {
    checkNotDisposed();
    for (var attempt = 1; ; attempt++) {
      final opened = await openPinned(key);
      if (opened == null) throw ObjectNotFoundError(key);
      try {
        final manifest = opened.manifest;
        if (manifest == null) return await _current.read(key);
        await debugBeforeOldRead?.call(key);
        return await _oldSide.oldRead(key, manifest);
      } on ObjectNotFoundError catch (error, stack) {
        if (!opened.unlocked || attempt == 2) {
          Error.throwWithStackTrace(error, stack);
        }
      } on CorruptedObjectError catch (error, stack) {
        if (!opened.unlocked || attempt == 2) {
          Error.throwWithStackTrace(error, stack);
        }
      } finally {
        await opened.end();
      }
    }
  }

  /// What `ChunkedBackendUpgrade.readStream` does.
  Stream<List<int>> readStream(String key) async* {
    checkNotDisposed();
    yield* _readStreamNow(key);
  }

  /// Streams [key] under the pin that [openPinned] takes.
  Stream<List<int>> _readStreamNow(String key) async* {
    final opened = await openPinned(key);
    if (opened == null) throw ObjectNotFoundError(key);
    try {
      yield* opened.openBody();
    } finally {
      await opened.end();
    }
  }

  /// Opens [key] for a read under a pin of its old chunks, and reads its info
  /// and body from one manifest. The local count goes first; then current is
  /// read; a missing object takes the shared pin, reads current again, and
  /// then reads the manifest. Answers null when the key has no object. A pin
  /// is kept only for an old object: [OpenedObject.end] gives it back.
  Future<OpenedObject?> openPinned(String key) async {
    _pins.pin(key);
    KeyLock? hold;
    var pinned = true;
    var served = false;
    Future<void> end() async {
      if (!pinned) return;
      pinned = false;
      await _endPin(key, hold, served: served);
    }

    try {
      final first = await currentVisible(key);
      if (first != null) {
        await end();
        return OpenedObject(first, () => _current.readStream(key), null, end);
      }
      if (await _oldSide.oldRecord(key) == null) {
        await end();
        final raw = await currentVisible(key);
        if (raw == null) return null;
        return OpenedObject(raw, () => _current.readStream(key), null, end);
      }
      hold = await _holds.pinShared(key);
      final second = await currentVisible(key);
      if (second != null) {
        await end();
        return OpenedObject(second, () => _current.readStream(key), null, end);
      }
      final manifest = await _oldSide.oldManifest(key);
      if (manifest == null) {
        await end();
        final raw = await currentVisible(key);
        if (raw == null) return null;
        return OpenedObject(raw, () => _current.readStream(key), null, end);
      }
      served = true;
      final opened = OpenedObject(
        _oldSide.oldInfo(key, manifest),
        () => listChunks(_oldSide.oldBody(manifest)),
        manifest,
        end,
      );
      opened.unlocked = _holds.offered && hold == null;
      return opened;
    } catch (error, stack) {
      await end();
      Error.throwWithStackTrace(error, stack);
    }
  }

  /// What `ChunkedBackendUpgrade.readRange` does.
  Future<Uint8List> readRange(
    String key, {
    required int start,
    required int length,
  }) async {
    checkNotDisposed();
    for (var attempt = 1; ; attempt++) {
      final opened = await openPinned(key);
      if (opened == null) throw ObjectNotFoundError(key);
      try {
        final manifest = opened.manifest;
        if (manifest == null) {
          return await _current.readRange(key, start: start, length: length);
        }
        return await _oldSide.oldReadRange(key, manifest, start, length);
      } on ObjectNotFoundError catch (error, stack) {
        if (!opened.unlocked || attempt == 2) {
          Error.throwWithStackTrace(error, stack);
        }
      } on CorruptedObjectError catch (error, stack) {
        if (!opened.unlocked || attempt == 2) {
          Error.throwWithStackTrace(error, stack);
        }
      } finally {
        await opened.end();
      }
    }
  }

  /// What `ChunkedBackendUpgrade.head` does.
  Future<ObjectInfo?> head(String key) async {
    checkNotDisposed();
    return visibleInfo(key);
  }

  /// What `ChunkedBackendUpgrade.listPage` does.
  Future<ListPage> listPage(
    String prefix, {
    String? cursor,
    required int limit,
    bool withInfo = false,
  }) async {
    checkNotDisposed();
    validatePageLimit(limit);
    final after = cursorKey(cursor, 'u', prefix);
    final (:keys, :listed) = await _visibleEntries(prefix);
    // The first key behind the cursor, by halves: the keys are in order.
    var from = 0;
    var to = after == null ? 0 : keys.length;
    while (from < to) {
      final middle = (from + to) ~/ 2;
      if (keys[middle].compareTo(after!) > 0) {
        to = middle;
      } else {
        from = middle + 1;
      }
    }
    final end = min(from + limit, keys.length);
    final page = keys.sublist(from, end);
    final entries = <ObjectEntry>[];
    for (final key in page) {
      final ObjectInfo? info;
      try {
        info = await visibleInfo(key);
      } on StorageError catch (error, stack) {
        if (!isUnreadableInfo(error)) Error.throwWithStackTrace(error, stack);
        final entry = listed[key];
        entries.add(
          ObjectEntry(
            key: key,
            storedBytes: entry?.storedBytes ?? 0,
            lastModified: entry?.lastModified ?? unknownLastModified,
          ),
        );
        continue;
      }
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
      cursor: end < keys.length ? 'u${page.last}' : null,
    );
  }
}
