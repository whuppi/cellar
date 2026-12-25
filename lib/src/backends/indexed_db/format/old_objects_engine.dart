/// The engine that serves and moves objects an older IndexedDB layout still
/// holds: current code, written once, serving every registered reader.
library;

import 'dart:async';
import 'dart:js_interop';
import 'dart:math' show min;
import 'dart:typed_data';

import 'package:cellar/src/backends/indexed_db/format/indexed_db_names.dart';
import 'package:cellar/src/backends/indexed_db/format/indexed_db_sizes.dart'
    show bodyPartSize;
import 'package:cellar/src/backends/indexed_db/format/old_objects.dart';
import 'package:cellar/src/backends/indexed_db/format/old_objects_engine_host.dart';
import 'package:cellar/src/backends/indexed_db/format/old_objects_page.dart';
import 'package:cellar/src/backends/indexed_db/format/old_read.dart';
import 'package:cellar/src/backends/indexed_db/format/old_tx_views.dart';
import 'package:cellar/src/backends/indexed_db/format/standing_old_object.dart';
import 'package:cellar/src/backends/indexed_db/indexed_db_connections.dart';
import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/contract/object_info.dart';
import 'package:cellar/src/foundation/crc32.dart';
import 'package:meta/meta.dart';
import 'package:web/web.dart' as web;

export 'package:cellar/src/backends/indexed_db/format/old_objects_engine_host.dart';
export 'package:cellar/src/backends/indexed_db/format/old_objects_page.dart'
    show OldObjectsPage;

/// Test hook: awaited by a read of an old object after it has chosen the
/// object's record and before it takes the object's lease. Null outside tests.
@visibleForTesting
Future<void> Function(String key)? debugBeforeOldLease;

/// Test hook: awaited by a read of an old object after it holds the object's
/// shared lease. Null outside tests.
@visibleForTesting
Future<void> Function(String key)? debugOldLeaseHeld;

/// Test hook: awaited by a take of a lease on a page with no lock manager,
/// once the take waits. Null outside tests.
Future<void> Function(String lease)? debugInPageWait;

/// Test hook: awaited when the drain starts, before it moves anything. Null
/// outside tests.
@visibleForTesting
Future<void> Function()? debugBeforeDrain;

/// Test hook: awaited by a move after it has read the object's parts into the
/// current layout and before it commits them, while it holds the old
/// object's lease. Null outside tests.
@visibleForTesting
Future<void> Function(String key)? debugBeforeOldMoveCommit;

/// Test hook: awaited by a move after it has committed the object into the
/// current layout and before it releases the old object's lease. Null outside
/// tests.
@visibleForTesting
Future<void> Function(String key)? debugAfterOldMoveCommit;

/// Test hook: awaited before the rows of a removed old object are reaped; a
/// throw skips the reap, as a tab that ends there does. Null outside tests.
@visibleForTesting
Future<void> Function(String key)? debugBeforeOldReap;

/// Test hook: told the length of each `Uint8List` that an old-object read
/// answers to its caller, and that the host answers from a read of the parts.
/// Null outside tests.
@visibleForTesting
void Function(int length)? debugHostReturn;

/// How a move of an old object ended. See [OldObjectsEngine.moveNow].
enum OldMove {
  /// The object is current: moved now, moved by another, or gone.
  moved,

  /// The record changed under the move, or a token collided: look it up again.
  changed,

  /// Another holder kept the object's lease for the whole wait, or the move
  /// was not asked to wait.
  held,
}

/// Serves and drains every old object the present readers hold, and moves
/// each object into the current layout when it is read or touched.
final class OldObjectsEngine {
  /// Builds the engine over the main path's host and the present readers,
  /// newest first.
  OldObjectsEngine(this._host, this._readers);

  final OldObjectsHost _host;
  final List<OldObjectReader> _readers;
  bool _draining = false;
  int _moved = 0;

  /// Objects the drain gave up on and so left old, counted in the notice.
  int _unmoved = 0;

  /// The keys of the objects the drain passed by because another held their
  /// lease: a read, or the drain of another tab, which moves them itself. A
  /// refused lease does not say which.
  final Set<String> _passed = {};
  final Set<String> _noticedUnknown = {};

  /// The old spaces of every present reader, in order.
  List<String> get spaces {
    final out = <String>[];
    for (final reader in _readers) {
      for (final space in reader.spaces) {
        if (!out.contains(space)) out.add(space);
      }
    }
    return out;
  }

  /// The object [reader] holds at [key], for a read or a move: a damaged one
  /// is its error.
  Future<OldObject?> _findWith(OldObjectReader reader, String key) async {
    final object = await _standingWith(reader, key);
    if (object?.damage case final damage?) throw damage;
    return object;
  }

  Future<OldObject?> _standingWith(OldObjectReader reader, String key) async {
    final db = await _host.rungDatabase(key);
    final tx = transactionOn(
      db,
      [for (final space in reader.spaces) space.toJS].toJS,
      'readonly',
    );
    final completer = Completer<OldObject?>();
    final oldTx = ReadOldTx(tx, reader.spaces.toSet(), key, (error, stack) {
      if (!completer.isCompleted) completer.completeError(error, stack);
    });
    try {
      reader.findIn(oldTx, key, (object) {
        if (!completer.isCompleted) completer.complete(object);
      });
    } catch (error, stack) {
      if (!completer.isCompleted) completer.completeError(error, stack);
    }
    return completer.future;
  }

  Future<({OldObjectReader reader, OldObject object})?> _find(
    String key,
  ) async {
    for (final reader in _readers) {
      final object = await _findWith(reader, key);
      if (object != null) return (reader: reader, object: object);
    }
    return null;
  }

  void _findInTx(
    OldTx tx,
    String key,
    void Function(({OldObjectReader reader, OldObject object})? found) then,
  ) {
    var index = 0;
    void next() {
      if (index >= _readers.length) {
        then(null);
        return;
      }
      final reader = _readers[index++];
      reader.findIn(ScopedOldTx(tx, reader.spaces), key, (object) {
        if (object != null) {
          then((reader: reader, object: object));
          return;
        }
        next();
      });
    }

    next();
  }

  ObjectInfo _infoOf(OldObject object) => ObjectInfo(
    key: object.key,
    size: object.size,
    storedBytes: object.size,
    contentType: object.contentType,
    metadata: object.metadata,
    lastModified: object.writtenAt,
    encrypted: false,
    etag: object.etag,
    agedFrom: null,
  );

  /// The object held for [key], damaged or not, or null.
  Future<StandingOldObject?> recordOf(String key) async {
    for (final reader in _readers) {
      final object = await _standingWith(reader, key);
      if (object != null) return StandingOldObject(object, _infoOf);
    }
    return null;
  }

  /// Places a read of the record held for [key] in [tx]; [then] gets it.
  void recordIn(
    OldTx tx,
    String key,
    void Function(StandingOldObject? standing) then,
  ) {
    _findInTx(tx, key, (found) {
      then(found == null ? null : StandingOldObject(found.object, _infoOf));
    });
  }

  /// Places a search for an object held below [prefix] in [tx]; [then] gets
  /// its key, or null.
  void firstUnderIn(OldTx tx, String prefix, void Function(String? key) then) {
    var index = 0;
    void next() {
      if (index >= _readers.length) {
        then(null);
        return;
      }
      final reader = _readers[index++];
      reader.firstUnderIn(ScopedOldTx(tx, reader.spaces), prefix, (key) {
        if (key != null) {
          then(key);
          return;
        }
        next();
      });
    }

    next();
  }

  /// What a listing answers for [object].
  ObjectInfo? infoOf(OldObject object) =>
      object.damage == null ? _infoOf(object) : null;

  /// The old objects of one page of a listing, placed in [tx] (see
  /// [placeOldPage]).
  void pageIn(
    web.IDBTransaction tx,
    String prefix, {
    String? after,
    required int limit,
    required Completer<OldObjectsPage> into,
  }) => placeOldPage(
    tx,
    _readers,
    spaces,
    prefix,
    after: after,
    limit: limit,
    into: into,
  );

  /// Up to [limit] records held under [prefix] after [after] in the readers'
  /// order, and the position to continue from, or null when done.
  Future<({List<ObjectInfo> records, String? next})> recordsUnder(
    String prefix, {
    String? after,
    int? limit,
  }) async {
    final records = <ObjectInfo>[];
    String? next;
    for (final reader in _readers) {
      if (limit != null && records.length >= limit) break;
      final db = await _host.rungDatabase(prefix);
      final remaining = limit == null ? 1 << 30 : limit - records.length;
      final page = await reader.listUnder(
        db,
        prefix,
        after: after,
        limit: remaining,
      );
      records.addAll([for (final object in page.objects) _infoOf(object)]);
      next = page.next;
      if (next != null) break;
      after = null;
    }
    return (records: records, next: next);
  }

  /// Removes the chunk rows of [key] that neither its manifest nor its removal
  /// record names, inside the main path's transaction.
  void reapIn(OldTx tx, String key) {
    for (final reader in _readers) {
      reader.reapIn(ScopedOldTx(tx, reader.spaces), key);
    }
  }

  /// Removes the old record of [key] inside the main path's transaction. The
  /// key holds no old object from its commit on. The rows a reader may still
  /// hold stay until [reapRemoved], which the caller starts after the commit.
  void removeIn(OldTx tx, String key) {
    _findInTx(tx, key, (found) {
      if (found == null) return;
      final reader = found.reader;
      final object = found.object;
      final readerTx = ScopedOldTx(tx, reader.spaces);
      reader.removeIn(readerTx, object, (removed) {
        if (removed) reader.reapIn(readerTx, key);
      });
    });
  }

  /// Takes the rows a removed old object at [key] left, when no reader holds
  /// them. It never waits and never fails: rows that must stay now are taken by
  /// the last reader's close, or by the drain of the next open.
  Future<void> reapRemoved(String key) async {
    for (final reader in _readers) {
      try {
        final db = await _host.rungDatabase(key);
        final removed = await reader.removedAt(db, key);
        if (removed != null) await _reap(reader, removed);
      } catch (_) {
        // The removal record stays, and the next drain finishes it.
      }
    }
  }

  /// Does what [reapRemoved] does for every removed old object under [prefix].
  Future<void> reapRemovedUnder(String prefix) async {
    for (final reader in _readers) {
      try {
        await _reapUnder(reader, prefix);
      } catch (_) {
        // The removal records stay, and the next drain finishes them.
      }
    }
  }

  Future<void> _reapUnder(OldObjectReader reader, String prefix) async {
    final db = await _host.rungDatabase(prefix);
    for (final removed in await reader.removedUnder(db, prefix)) {
      try {
        await _reap(reader, removed);
      } on StorageError {
        // This removal record stays for the next open.
      }
    }
  }

  Future<void> _reap(OldObjectReader reader, OldObject removed) async {
    if (!await _host.mayDrain()) return;
    await debugBeforeOldReap?.call(removed.key);
    final release = await _host.takeExclusive(removed.lease, wait: false);
    if (release == null) return;
    try {
      await _host.rungWrite<void>(
        reader.spaces,
        removed.key,
        (tx) => reader.reapNamedIn(ScopedOldTx(tx, reader.spaces), removed.key),
      );
    } finally {
      await release();
    }
  }

  /// Removes the old records of every object under [prefix] inside the main
  /// path's transaction. The rows a reader may still hold stay until
  /// [reapRemovedUnder], which the caller starts after the commit.
  void removeUnderIn(OldTx tx, String prefix) {
    for (final reader in _readers) {
      reader.removeUnderIn(ScopedOldTx(tx, reader.spaces), prefix);
    }
  }

  /// Opens the object at [key] for reads. The shared lease of its generation is
  /// taken here and given up by the handle's close, so every part read under the
  /// handle is of the one object the handle opened.
  ///
  /// One lease identifies an old object for certain: no build that can open
  /// this store writes an object into an old space, so an old object can only
  /// stay or go. A drain passes the key by while the lease is held. A change of
  /// the key does not wait: it leaves the object's rows to the readers that hold
  /// them (see [reapRemoved]). The read is of every byte the object's rows hold.
  /// With [from] it begins there, and ends at the size the record states, as a
  /// range read of the older build did.
  Future<OldRead> openRead(String key, {int? from}) async {
    final found = await _find(key);
    if (found == null) throw ObjectNotFoundError(key);
    final first = found.object;
    final reader = found.reader;
    final db = await _host.rungDatabase(key);
    await debugBeforeOldLease?.call(key);
    final release = await _host.holdShared(first.lease);
    await debugOldLeaseHeld?.call(key);
    final read = OldRead(
      first,
      (start) => from == null
          ? OldRead.without(reader.body(db, first), start)
          : reader.body(db, first, start: start, end: first.size),
      (body) => _checkedAgainst(reader, key, first, body),
      () async {
        await release();
        // A change under this read left the object's rows to it.
        await reapRemoved(key);
      },
      from == null ? null : first.size,
    );
    try {
      await _sameRecord(reader, key, first);
      await read.begin(from ?? 0);
    } catch (error, stack) {
      await read.close();
      Error.throwWithStackTrace(error, stack);
    }
    return read;
  }

  /// Every byte of the object held at [key].
  Future<Uint8List> readWhole(String key) async {
    final read = await openRead(key);
    try {
      final builder = BytesBuilder(copy: false);
      while (true) {
        final part = await read.part(builder.length, bodyPartSize);
        if (part.isEmpty) return builder.takeBytes();
        builder.add(part);
      }
    } finally {
      await read.close();
    }
  }

  /// Fails with [ObjectNotFoundError] unless the record at [key] is still the
  /// one [first] describes: what makes the lease just taken the lease of the
  /// object that stands.
  Future<void> _sameRecord(
    OldObjectReader reader,
    String key,
    OldObject first,
  ) async {
    final now = await _findWith(reader, key);
    if (now == null || now.proof != first.proof) {
      throw ObjectNotFoundError(key);
    }
  }

  /// Runs a read of the object [first] at [key]. When the read fails with a
  /// corrupted object and the key no longer holds the same record (it was
  /// moved, overwritten or deleted meanwhile), the failure is
  /// [ObjectNotFoundError]: the caller looks the key up again. The same record
  /// keeps its failure.
  Future<T> _checkedAgainst<T>(
    OldObjectReader reader,
    String key,
    OldObject first,
    Future<T> Function() read,
  ) async {
    try {
      return await read();
    } on CorruptedObjectError catch (error, stack) {
      final now = await _findWith(reader, key);
      if (now == null || now.proof != first.proof) {
        throw ObjectNotFoundError(key);
      }
      Error.throwWithStackTrace(error, stack);
    }
  }

  /// The bytes `[start, start+length)` of the object held at [key].
  Future<Uint8List> readRange(
    String key, {
    required int start,
    required int length,
  }) async {
    final read = await openRead(key, from: start);
    try {
      return await read.part(start, length);
    } finally {
      await read.close();
    }
  }

  /// Rewrites the object at [key] in the current format, keeping its etag,
  /// dates and metadata, and answers how it ended: [OldMove.moved] when the
  /// object is current (moved now, by another, or gone), [OldMove.changed]
  /// when the record changed under the move, and [OldMove.held] when another
  /// holder kept the lease, past the wait when [waitForLease] is on. No room
  /// is a [StorageFullError]. A caller of a user's change passes
  /// [waitForLease]; the drain never waits. The waiter holds no lock the
  /// mover needs: a reader holds a lease only inside a read, and the mover
  /// takes no lock a waiter holds.
  Future<OldMove> moveNow(String key, {bool waitForLease = false}) async {
    final initial = await _find(key);
    if (initial == null) return OldMove.moved;
    final reader = initial.reader;
    final first = initial.object;
    final letGoOld = await _host.takeExclusive(first.lease, wait: waitForLease);
    if (letGoOld == null) return OldMove.held;
    String? token;
    Future<void> Function()? letGoNew;
    var committed = false;
    try {
      final again = await _findWith(reader, key);
      if (again == null) return OldMove.moved;
      if (again.proof != first.proof) return OldMove.changed;

      token = _host.newToken();
      letGoNew = await _host.lockGeneration(token);
      // A token is new and random; null is a collision, so leave it unmoved.
      if (letGoNew == null) {
        token = null;
        return OldMove.changed;
      }
      final noted = await _host.noteConnection(key);
      final crc = Crc32();
      var size = 0;
      var partCount = 0;
      var pieces = <Uint8List>[];
      var fill = 0;
      final partSize = _host.partSize;
      Future<void> flush() async {
        await _host.putPart(key, token!, partCount++, pieces, fill);
        pieces = <Uint8List>[];
        fill = 0;
      }

      Future<void> addBytes(Uint8List bytes) async {
        crc.add(bytes);
        size += bytes.length;
        var offset = 0;
        while (offset < bytes.length) {
          final take = min(partSize - fill, bytes.length - offset);
          pieces.add(Uint8List.fromList(bytes.sublist(offset, offset + take)));
          fill += take;
          offset += take;
          if (fill == partSize) await flush();
        }
      }

      final db = await _host.rungDatabase(key);
      try {
        await _checkedAgainst(reader, key, first, () async {
          await for (final piece in reader.body(db, first)) {
            await addBytes(piece);
          }
        });
      } on ObjectNotFoundError {
        // Overwritten or deleted under the move: the record is not this move's.
        return OldMove.changed;
      }
      if (fill > 0) await flush();
      if (size != first.size && await reader.holdsUncounted(db, first)) {
        throw CorruptedObjectError(
          key,
          cause: 'its own metadata counts fewer chunks than the store holds',
        );
      }
      final readBack = await _host.readParts(
        key,
        token,
        partCount,
        (length) => debugHostReturn?.call(length),
      );
      if (readBack.size != size || readBack.crc != crc.value) {
        throw CorruptedObjectError(
          key,
          cause: 'the moved copy did not match the bytes read',
        );
      }
      await debugBeforeOldMoveCommit?.call(key);
      try {
        await _host.rungWrite<void>(
          [indexedDbObjectsStore, indexedDbPartsStore, ...reader.spaces],
          key,
          (tx) => _host.partsKept(tx, key, token!, partCount, noted, () {
            final objects = tx.store(indexedDbObjectsStore);
            tx.read(objects.get(key.toJS), (existing) {
              if (existing != null) {
                tx.fail(PreconditionFailedError(key, expected: first.etag));
                return;
              }
              tx.put(
                indexedDbObjectsStore,
                _host.currentRecord(
                  size: size,
                  contentType: first.contentType,
                  metadata: first.metadata,
                  writtenAt: first.writtenAt,
                  agedFrom: null,
                  generation: token!,
                  partCount: partCount,
                  crc32: _host.keepsChecksums ? Crc32.text(crc.value) : null,
                  rev: null,
                ),
                key.toJS,
              );
              final readerTx = ScopedOldTx(tx, reader.spaces);
              reader.removeIn(readerTx, first, (removed) {
                if (!removed) {
                  tx.fail(PreconditionFailedError(key, expected: first.etag));
                  return;
                }
                reader.reclaim(readerTx, first);
              });
            });
          }),
          counts: false,
        );
        committed = true;
        await debugAfterOldMoveCommit?.call(key);
      } on PreconditionFailedError {
        committed = false;
      }
      if (!committed) return OldMove.changed;
      _moved++;
      final releaseNew = letGoNew;
      letGoNew = null;
      await releaseNew();
      return OldMove.moved;
    } on StorageFullError catch (error, stack) {
      Error.throwWithStackTrace(error, stack);
    } finally {
      if (!committed && token != null) {
        try {
          await letGoNew?.call();
        } catch (_) {
          // The lock is released when its context ends.
        }
        try {
          await _host.sweepGeneration(key, token);
        } catch (_) {
          // The normal sweep takes the orphan parts later.
        }
      }
      await letGoOld();
      // A change that removed the object while this move held its lease could
      // not take the rows it left.
      if (!committed) await reapRemoved(key);
    }
  }

  /// Moves the object at [key], or leaves it old and counts it: one object that
  /// cannot be moved does not stop the drain, and it is never left in silence.
  /// An object whose lease another holds is passed by for this open and counted
  /// apart, as held.
  Future<void> _moveOrSkip(String key, void Function() noRoom) async {
    try {
      final answer = await moveNow(key);
      if (answer == OldMove.held) _passed.add(key);
      if (answer != OldMove.changed) return;
      // Changed or gone by another hand is done; still there is not moved.
      if (await _find(key) != null) _unmoved++;
    } on StorageFullError {
      _unmoved++;
      noRoom();
    } catch (_) {
      // Throws, and so ends the drain, when the store was closed under it.
      await _host.rungDatabase(key);
      _unmoved++;
    }
  }

  /// Serves and drains every old object in the background.
  Future<void> drain() async {
    if (_draining) return;
    if (!await _host.mayDrain()) return;
    _draining = true;
    _unmoved = 0;
    _passed.clear();
    await debugBeforeDrain?.call();
    var noRoom = false;
    try {
      for (final reader in _readers) {
        final db = await _host.rungDatabase('');
        await _reapUnder(reader, '');
        String? after;
        while (true) {
          final page = await reader.listUnder(db, '', after: after, limit: 64);
          for (final object in page.objects) {
            if (noRoom) {
              _unmoved++;
              continue;
            }
            await _moveOrSkip(object.key, () => noRoom = true);
          }
          if (page.next == null) break;
          after = page.next;
        }
        final unknown = await reader.unknownKeys(db);
        for (final key in unknown) {
          if (!_noticedUnknown.add(key)) continue;
          _host.notice(
            'the store holds a record at "$key" in a shape this version '
            'cannot read; it was left as it is',
          );
        }
      }
    } finally {
      _draining = false;
      if (_moved > 0 || _unmoved > 0 || _passed.isNotEmpty) {
        final passed =
            '${_passed.length} were held by a read or by another tab and are '
            'left to it or to a later open';
        final tail = _unmoved > 0 ? '; $_unmoved could not be moved' : '';
        _host.notice(
          _moved == 0 && _unmoved == 0
              ? 'this store holds objects in an older layout; $passed'
              : 'this store held objects in an older layout; $_moved were moved'
                    '$tail${_passed.isEmpty ? '' : '; $passed'}',
        );
      }
    }
  }
}
