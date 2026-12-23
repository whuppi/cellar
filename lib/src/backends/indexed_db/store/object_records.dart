import 'dart:async';
import 'dart:js_interop';

import 'package:cellar/src/backends/indexed_db/format/indexed_db_names.dart';
import 'package:cellar/src/backends/indexed_db/format/indexed_db_ranges.dart';
import 'package:cellar/src/backends/indexed_db/format/old_objects_engine.dart';
import 'package:cellar/src/backends/indexed_db/indexed_db_connections.dart';
import 'package:cellar/src/backends/indexed_db/store/idb_connection.dart';
import 'package:cellar/src/backends/indexed_db/store/idb_requests.dart';
import 'package:cellar/src/backends/indexed_db/store/idb_transactions.dart';
import 'package:cellar/src/backends/indexed_db/store/object_rows.dart';
import 'package:cellar/src/backends/indexed_db/store/older_objects.dart';
import 'package:cellar/src/backends/indexed_db/whole_number.dart';
import 'package:cellar/src/contract/capabilities/stored_bytes.dart';
import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/contract/object_info.dart';
import 'package:cellar/src/contract/write_options.dart';
import 'package:cellar/src/foundation/key_queue.dart';
import 'package:cellar/src/rules/key_validation.dart';
import 'package:web/web.dart' as web;

/// The `objects` rows: found, parsed, built, and what a caller sees of one.
final class ObjectRecords {
  /// Made once by the backend, after the parts it works with.
  ObjectRecords({
    required this._connection,
    required this._older,
    required this._rows,
    required this._transactions,
  });
  final IdbConnection _connection;
  final OlderObjects _older;
  final ObjectRows _rows;
  final IdbTransactions _transactions;

  /// What the store says about the stored bytes of its objects.
  final StoredBytesEmitter reports = StoredBytesEmitter();

  /// Serialises the changes of one key by this instance.
  final KeyQueue queue = KeyQueue();

  /// The row of [key] in the current layout, or null.
  Future<ParsedRecord?> read(String key) => _transactions.read(key, () async {
    final db = await _connection.toRead(key);
    final store = transactionOn(
      db,
      indexedDbObjectsStore.toJS,
      'readonly',
    ).objectStore(indexedDbObjectsStore);
    final raw = await readRequest(store.get(key.toJS), key);
    return raw == null ? null : _rows.parse(key, raw);
  });

  /// Looks [key] up in the current store, then in the rung, asking the
  /// current store once more when the rung has nothing: a move between the
  /// two reads leaves the object in the current store and not yet out of the
  /// rung's view of what it holds.
  Future<({ParsedRecord? current, ObjectInfo? old})> find(String key) async {
    final current = await read(key);
    if (current != null) return (current: current, old: null);
    final rung = _older.engine;
    if (rung == null) return (current: null, old: null);
    final old = await rung.recordOf(key);
    if (old != null) return (current: null, old: old);
    final again = await read(key);
    return (current: again, old: null);
  }

  /// Checks, before a byte is written, what the commit checks again: the
  /// condition of [options] and a key in the way. Answers the row there now.
  Future<ParsedRecord?> precheckWrite(String key, WriteOptions options) =>
      _transactions.read(key, () async {
        final found = await find(key);
        final current = found.current;
        if (current != null) {
          _rows.checkCondition(
            key,
            current,
            ifAbsent: options.ifAbsent,
            ifMatch: options.ifMatch,
          );
          return current;
        }
        final old = found.old;
        if (old != null) {
          final actual = old.etag;
          if (options.ifAbsent ||
              (options.ifMatch != null && actual != options.ifMatch)) {
            throw PreconditionFailedError(
              key,
              expected: options.ifMatch,
              actual: actual,
            );
          }
          return null;
        }
        _rows.checkCondition(
          key,
          null,
          ifAbsent: options.ifAbsent,
          ifMatch: options.ifMatch,
        );
        final conflict = await _conflictOf(key);
        if (conflict != null) {
          throw KeyConflictError(key, conflictsWith: conflict);
        }
        return null;
      });

  /// The key of an object that stands in the way of a new object at [key]:
  /// its nearest ancestor that is an object, else an object below it.
  Future<String?> _conflictOf(String key) => _transactions.read(key, () async {
    final conflict = await _conflictOfObjects(key);
    if (conflict != null) return conflict;
    final rung = _older.engine;
    if (rung == null) return null;
    for (final ancestor in keyAncestors(key)) {
      if (await rung.recordOf(ancestor) != null) return ancestor;
    }
    final page = await rung.recordsUnder('$key/', limit: 1);
    if (page.records.isNotEmpty) return page.records.first.key;
    // A move between the objects and rung views could have carried a
    // conflicting object into the current store.
    return _conflictOfObjects(key);
  });

  Future<String?> _conflictOfObjects(String key) async {
    final db = await _connection.toRead(key);
    final ancestors = keyAncestors(key);
    final prefix = '$key/';
    final tx = transactionOn(db, indexedDbObjectsStore.toJS, 'readonly');
    final objects = tx.objectStore(indexedDbObjectsStore);
    final counts = [for (final a in ancestors) objects.count(a.toJS)];
    final cursorReq = objects.openKeyCursor(keysUnder(prefix));
    final results = await Future.wait([
      for (final request in counts) readRequest(request, key),
    ]);
    for (var i = 0; i < ancestors.length; i++) {
      final count = results[i];
      if (count != null && count.isA<JSNumber>()) {
        final under =
            wholeNumberOf(count.dartify()) ?? (count as JSNumber).toDartInt;
        if (under > 0) return ancestors[i];
      }
    }
    final cursor = await readRequest(cursorReq, key);
    if (cursor != null) {
      return ((cursor as web.IDBCursor).key! as JSString).toDart;
    }
    return null;
  }

  /// Fails the transaction when an object above or below [key] exists, else runs
  /// [proceed].
  void checkKeyRuleInTx(WriteTx tx, String key, void Function() proceed) {
    final ancestors = keyAncestors(key);
    var index = 0;
    final objects = tx.store(indexedDbObjectsStore);
    final rung = _older.engine;
    void checkOldUnder() {
      if (rung == null) {
        proceed();
        return;
      }
      rung.firstUnderIn(tx, '$key/', (found) {
        if (found != null) {
          tx.fail(KeyConflictError(key, conflictsWith: found));
          return;
        }
        proceed();
      });
    }

    void checkUnder() {
      final prefix = '$key/';
      tx.read(objects.openKeyCursor(keysUnder(prefix)), (cursor) {
        if (cursor != null) {
          final first = ((cursor as web.IDBCursor).key! as JSString).toDart;
          tx.fail(KeyConflictError(key, conflictsWith: first));
          return;
        }
        checkOldUnder();
      });
    }

    void next() {
      if (index >= ancestors.length) {
        checkUnder();
        return;
      }
      final ancestor = ancestors[index++];
      tx.read(objects.count(ancestor.toJS), (count) {
        final under =
            wholeNumberOf(count?.dartify()) ?? (count! as JSNumber).toDartInt;
        if (under > 0) {
          tx.fail(KeyConflictError(key, conflictsWith: ancestor));
          return;
        }
        if (rung == null) {
          next();
          return;
        }
        rung.recordIn(tx, ancestor, (info) {
          if (info != null) {
            tx.fail(KeyConflictError(key, conflictsWith: ancestor));
            return;
          }
          next();
        });
      });
    }

    next();
  }

  /// Makes the old object at [key] current for a user's change: moved here, by
  /// another instance or tab, or gone. A move that finds the record changed
  /// looks the key up again, at most a few times; a lease held past the wait
  /// throws a [WriteError], since a change cannot wait for ever.
  Future<void> makeCurrent(String key, OldObjectsEngine rung) async {
    for (var attempt = 0; attempt < 4; attempt++) {
      final found = await find(key);
      if (found.current != null || found.old == null) return;
      final answer = await rung.moveNow(key, waitForLease: true);
      if (answer == OldMove.moved) return;
      if (answer == OldMove.held) {
        throw WriteError(key, cause: 'the object is held by a reader');
      }
    }
    throw WriteError(key, cause: 'the object kept changing');
  }

  // ── Copy ────────────────────────────────────────────────────────────

  /// Fails when a copy or a move cannot land at [destKey].
  Future<void> precheckDest(String destKey) async {
    final found = await find(destKey);
    if (found.current != null || found.old != null) return;
    final conflict = await _conflictOf(destKey);
    if (conflict != null) {
      throw KeyConflictError(destKey, conflictsWith: conflict);
    }
  }
}
