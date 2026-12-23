/// The engine that serves and moves objects an older IndexedDB layout still
/// holds: current code, written once, serving every registered reader.
library;

import 'dart:async';
import 'dart:js_interop';
import 'dart:math' show min;
import 'dart:typed_data';

import 'package:cellar/src/backends/indexed_db/format/indexed_db_names.dart';
import 'package:cellar/src/backends/indexed_db/format/old_objects.dart';
import 'package:cellar/src/backends/indexed_db/indexed_db_connections.dart';
import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/contract/list_page.dart' show probePrefixesOf;
import 'package:cellar/src/contract/object_info.dart';
import 'package:cellar/src/foundation/crc32.dart';
import 'package:meta/meta.dart';
import 'package:web/web.dart' as web;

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

/// The main path's side of the engine: the current layout's store, parts,
/// locks and record builder. No reader sees this interface.
abstract interface class OldObjectsHost {
  /// The open connection, opening it when closed; [key] names a failure.
  Future<web.IDBDatabase> rungDatabase(String key);

  /// Runs [body] in one read-write transaction over [stores] and completes
  /// when it has committed; [key] names a failure.
  Future<T> rungWrite<T>(
    List<String> stores,
    String key,
    T Function(OldTx tx) body, {
    bool counts = false,
  });

  /// The connection count now, once the store is open: a write notes it before
  /// its first part.
  Future<int> noteConnection(String key);

  /// Runs [proceed] inside a commit's transaction, counting the parts of
  /// [generation] first when the store was reopened since [noted]; fewer than
  /// [partCount] fails the transaction.
  void partsKept(
    OldTx tx,
    String key,
    String generation,
    int partCount,
    int noted,
    void Function() proceed,
  );

  /// A fresh random generation token.
  String newToken();

  /// The fixed size of one stored part in the current format.
  int get partSize;

  /// Whether the current store keeps a checksum of every object it commits.
  bool get keepsChecksums;

  /// Takes the exclusive lock of generation [token] when it is free and
  /// answers the release, or null when a token collision holds it.
  Future<Future<void> Function()?> lockGeneration(String token);

  /// Takes the exclusive lock of [lease] answering its release, or null when
  /// it is held: at once when not [wait], else after waiting for the holders
  /// to let go, and null when that wait runs out.
  Future<Future<void> Function()?> takeExclusive(
    String lease, {
    required bool wait,
  });

  /// Takes the shared lock of [lease] and answers the release.
  Future<Future<void> Function()> holdShared(String lease);

  /// Stores [blob] as part [index] of generation [token] of [key], one part
  /// per transaction.
  Future<void> putPart(String key, String token, int index, web.Blob blob);

  /// The bytes of the parts of generation [token] of [key], in order.
  Future<Uint8List> readParts(String key, String token, int partCount);

  /// Deletes the parts of generation [generation] of [key] when its lock is
  /// free.
  Future<void> sweepGeneration(String key, String generation);

  /// The current format's record, with no rev when [rev] is null (its etag
  /// is then the one its written time gives).
  JSObject currentRecord({
    required int size,
    required String? contentType,
    required Map<String, String> metadata,
    required DateTime writtenAt,
    required DateTime? agedFrom,
    required String generation,
    required int partCount,
    required String? crc32,
    required String? rev,
  });

  /// Tells the application's notice once what the engine did.
  void notice(String message);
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

  /// Objects the drain could not read and so left old, counted in the notice.
  int _damaged = 0;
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

  Future<OldObject?> _findWith(OldObjectReader reader, String key) async {
    final db = await _host.rungDatabase(key);
    final tx = transactionOn(
      db,
      [for (final space in reader.spaces) space.toJS].toJS,
      'readonly',
    );
    final completer = Completer<OldObject?>();
    final oldTx = _ReadOldTx(tx, reader.spaces.toSet(), (error, stack) {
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
      reader.findIn(_ScopedOldTx(tx, reader.spaces), key, (object) {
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

  /// The record held for [key], or null.
  Future<ObjectInfo?> recordOf(String key) async {
    final found = await _find(key);
    return found == null ? null : _infoOf(found.object);
  }

  /// Places a read of the record held for [key] in [tx]; [then] gets it.
  void recordIn(OldTx tx, String key, void Function(ObjectInfo? info) then) {
    _findInTx(tx, key, (found) {
      then(found == null ? null : _infoOf(found.object));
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
      reader.firstUnderIn(_ScopedOldTx(tx, reader.spaces), prefix, (key) {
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
  ObjectInfo infoOf(OldObject object) => _infoOf(object);

  /// The old objects of one page of a listing, placed in [tx], the listing's
  /// transaction over the current store and the old spaces. Each reader's
  /// first [limit] objects with a key after [after], in record order, and the
  /// objects held under the proper prefixes of its last one: the candidates
  /// the page's merge needs (see `mergePageKeys`).
  Future<({List<OldObject> scanned, List<OldObject> probed})> pageIn(
    web.IDBTransaction tx,
    String prefix, {
    String? after,
    required int limit,
  }) {
    final done =
        Completer<({List<OldObject> scanned, List<OldObject> probed})>();
    final oldTx = _ReadOldTx(tx, spaces.toSet(), (error, stack) {
      if (!done.isCompleted) done.completeError(error, stack);
    });
    final scanned = <OldObject>[];
    final probed = <OldObject>[];
    var readerAt = 0;
    void nextReader() {
      if (readerAt >= _readers.length) {
        done.complete((scanned: scanned, probed: probed));
        return;
      }
      final reader = _readers[readerAt++];
      final scope = _ScopedOldTx(oldTx, reader.spaces);
      reader.scanIn(
        scope,
        prefix,
        after: after,
        limit: limit,
        then: (objects) {
          scanned.addAll(objects);
          if (objects.length < limit) {
            nextReader();
            return;
          }
          final probes = probePrefixesOf(
            objects.last.key,
            prefix: prefix,
            after: after,
          );
          var probeAt = 0;
          void nextProbe() {
            if (probeAt >= probes.length) {
              nextReader();
              return;
            }
            reader.probeIn(scope, probes[probeAt++], (object) {
              if (object != null) probed.add(object);
              nextProbe();
            });
          }

          nextProbe();
        },
      );
    }

    nextReader();
    return done.future;
  }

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

  /// Removes the chunk rows of [key] that its manifest does not name, inside
  /// the main path's transaction.
  void reapIn(OldTx tx, String key) {
    for (final reader in _readers) {
      reader.reapIn(_ScopedOldTx(tx, reader.spaces), key);
    }
  }

  /// Removes the old record of [key] inside the main path's transaction.
  void removeIn(OldTx tx, String key) {
    _findInTx(tx, key, (found) {
      if (found == null) return;
      final reader = found.reader;
      final object = found.object;
      final readerTx = _ScopedOldTx(tx, reader.spaces);
      reader.removeIn(readerTx, object, (removed) {
        if (removed) reader.reclaim(readerTx, object);
      });
    });
  }

  /// Removes the old records of every object under [prefix] inside the main
  /// path's transaction.
  void removeUnderIn(OldTx tx, String prefix) {
    for (final reader in _readers) {
      reader.removeUnderIn(_ScopedOldTx(tx, reader.spaces), prefix);
    }
  }

  /// The bytes `[start, start+length)` of the object held at [key].
  Future<Uint8List> readRange(
    String key, {
    required int start,
    required int length,
  }) async {
    final found = await _find(key);
    if (found == null) throw ObjectNotFoundError(key);
    final first = found.object;
    if (first.size == 0 || start >= first.size || length <= 0) {
      return Uint8List(0);
    }
    final end = min(start + length, first.size);
    final reader = found.reader;
    final db = await _host.rungDatabase(key);
    await debugBeforeOldLease?.call(key);
    final release = await _host.holdShared(first.lease);
    await debugOldLeaseHeld?.call(key);
    try {
      // The drain may have moved the object while this read waited for the lease:
      // the lease is held now, so the record found here is the one to read.
      final now = await _findWith(reader, key);
      if (now == null || now.proof != first.proof) {
        throw ObjectNotFoundError(key);
      }
      return await _checkedAgainst(reader, key, first, () async {
        final builder = BytesBuilder(copy: false);
        await for (final piece in reader.body(
          db,
          first,
          start: start,
          end: end,
        )) {
          builder.add(piece);
        }
        return builder.takeBytes();
      });
    } finally {
      await release();
    }
  }

  /// Runs a read of the object [first] at [key]. When the read fails with a
  /// corrupted object and the key no longer holds the same record (it was moved,
  /// overwritten or deleted meanwhile), the failure is [ObjectNotFoundError]: the
  /// caller looks the key up again. The same record keeps its failure.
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
        final blob = web.Blob(
          <web.BlobPart>[for (final p in pieces) p.toJS].toJS,
        );
        await _host.putPart(key, token!, partCount++, blob);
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
      if (size != first.size) {
        throw CorruptedObjectError(
          key,
          cause: 'the chunks hold $size bytes, the manifest says ${first.size}',
        );
      }
      final readBack = await _host.readParts(key, token, partCount);
      if (readBack.length != size || Crc32.of(readBack) != crc.value) {
        throw CorruptedObjectError(
          key,
          cause: 'the moved copy did not match the bytes read',
        );
      }
      await debugBeforeOldMoveCommit?.call(key);
      try {
        await _host.rungWrite<void>(
          [indexedDbObjectsStore, ...reader.spaces],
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
                  size: first.size,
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
              final readerTx = _ScopedOldTx(tx, reader.spaces);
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
    }
  }

  Future<void> _moveOrSkip(String key, void Function() noRoom) async {
    try {
      await moveNow(key);
    } on StorageFullError {
      noRoom();
    } on PreconditionFailedError {
      // Changed under the move: the object stays as it is for the next open.
    } on CorruptedObjectError {
      // One damaged object does not stop the drain: the others still move.
      _damaged++;
    }
  }

  /// Serves and drains every old object in the background.
  Future<void> drain() async {
    if (_draining) return;
    _draining = true;
    _damaged = 0;
    await debugBeforeDrain?.call();
    var noRoom = false;
    try {
      for (final reader in _readers) {
        final db = await _host.rungDatabase('');
        String? after;
        while (true) {
          final page = await reader.listUnder(db, '', after: after, limit: 64);
          for (final object in page.objects) {
            if (noRoom) continue;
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
      if (_moved > 0 || _damaged > 0) {
        final tail = _damaged > 0 ? '; $_damaged could not be moved' : '';
        _host.notice(
          'this store held objects in an older layout; $_moved were moved$tail',
        );
      }
    }
  }
}

/// An [OldTx] view that returns stores only from its reader's spaces; every
/// reader call sees one of these, so a reader that asks for another layout's
/// store gets an error before the browser sees the request (wall 12).
final class _ScopedOldTx implements OldTx {
  _ScopedOldTx(this._inner, List<String> spaces) : _spaces = spaces.toSet();

  final OldTx _inner;
  final Set<String> _spaces;

  @override
  web.IDBObjectStore store(String name) {
    if (!_spaces.contains(name)) {
      throw StateError('the reader asked for a store outside its spaces');
    }
    return _inner.store(name);
  }

  @override
  void put(String store, JSAny? value, JSAny key) {
    _checkSpace(store);
    _inner.put(store, value, key);
  }

  @override
  void delete(String store, JSAny key) {
    _checkSpace(store);
    _inner.delete(store, key);
  }

  @override
  void deletePrefix(String store, String prefix, web.IDBKeyRange range) {
    _checkSpace(store);
    _inner.deletePrefix(store, prefix, range);
  }

  @override
  void clear(String store) {
    _checkSpace(store);
    _inner.clear(store);
  }

  @override
  void deleteAt(String store, web.IDBCursorWithValue cursor) {
    _checkSpace(store);
    _inner.deleteAt(store, cursor);
  }

  void _checkSpace(String name) {
    if (!_spaces.contains(name)) {
      throw StateError('the reader asked for a store outside its spaces');
    }
  }

  @override
  void read(web.IDBRequest request, void Function(JSAny? value) then) =>
      _inner.read(request, then);

  @override
  void fail(Object error) => _inner.fail(error);
}

final class _ReadOldTx implements OldTx {
  _ReadOldTx(this._tx, this._spaces, this._onError);

  final web.IDBTransaction _tx;
  final Set<String> _spaces;
  final void Function(Object error, StackTrace stack) _onError;

  @override
  web.IDBObjectStore store(String name) {
    if (!_spaces.contains(name)) {
      throw StateError('the reader asked for a store outside its spaces');
    }
    return _tx.objectStore(name);
  }

  /// A read transaction writes nothing: a write through it is a bug in cellar.
  Never _readOnly(String call) =>
      throw StateError('$call writes through a read transaction');

  @override
  void put(String store, JSAny? value, JSAny key) => _readOnly('put');

  @override
  void delete(String store, JSAny key) => _readOnly('delete');

  @override
  void deletePrefix(String store, String prefix, web.IDBKeyRange range) =>
      _readOnly('deletePrefix');

  @override
  void clear(String store) => _readOnly('clear');

  @override
  void deleteAt(String store, web.IDBCursorWithValue cursor) =>
      _readOnly('deleteAt');

  @override
  void read(web.IDBRequest request, void Function(JSAny? value) then) {
    request.onsuccess = ((web.Event _) {
      try {
        then(request.result);
      } catch (error, stack) {
        _onError(error, stack);
      }
    }).toJS;
    request.onerror = ((web.Event _) {
      _onError(StateError('request failed'), StackTrace.current);
    }).toJS;
  }

  @override
  void fail(Object error) {
    _onError(error, StackTrace.current);
  }
}
