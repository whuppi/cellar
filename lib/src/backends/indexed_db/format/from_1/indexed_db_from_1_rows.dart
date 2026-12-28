/// How the 1.0.0 reader reads the rows of `files`: one at a time, never taking
/// a value the browser did not give for a row that is not there.
library;

import 'dart:async';
import 'dart:js_interop';

import 'package:cellar/src/backends/indexed_db/format/old_objects.dart';
import 'package:cellar/src/backends/indexed_db/format/old_tx_views.dart'
    show requestFailure;
import 'package:cellar/src/backends/indexed_db/indexed_db_connections.dart';
import 'package:cellar/src/contract/errors.dart' show ReadError;
import 'package:web/web.dart' as web;

import 'indexed_db_from_1_names.dart';
import 'indexed_db_from_1_records.dart' show wholeNumberOf;

/// The shape of a chunk row's key: its owner, generation and index.
final RegExp chunkRowKey = RegExp(indexedDbFrom1ChunkKeyPattern);

/// The rule of every read of a 1.0.0 row: a `get` that answers nothing is
/// believed only with a `count` of the same key that answers 0 in the same
/// transaction. A count of 1 asks one more `get`; if that answers nothing too,
/// the read failed and the transaction fails with a [ReadError], so nothing is
/// changed or deleted.
void rowIn(OldTx tx, String store, String key, void Function(JSAny? row) then) {
  tx.read(tx.store(store).get(key.toJS), (row) {
    if (row != null) {
      then(row);
      return;
    }
    tx.read(tx.store(store).count(key.toJS), (count) {
      if (countOf(count) == 0) {
        then(null);
        return;
      }
      tx.read(tx.store(store).get(key.toJS), (again) {
        if (again != null) {
          then(again);
          return;
        }
        tx.fail(_noValue(key));
      });
    });
  });
}

/// The rule of [rowIn], for a read in a transaction of its own.
Future<JSAny?> rowOf(web.IDBDatabase db, String store, String key) async {
  final tx = transactionOn(db, store.toJS, 'readonly');
  return rowFrom(tx.objectStore(store), key);
}

/// The rule of [rowIn], for a read of [objects], a store of a transaction that
/// only reads.
Future<JSAny?> rowFrom(web.IDBObjectStore objects, String key) async {
  final row = await replyOf(objects.get(key.toJS), key);
  if (row != null) return row;
  if (countOf(await replyOf(objects.count(key.toJS), key)) == 0) return null;
  final again = await replyOf(objects.get(key.toJS), key);
  if (again != null) return again;
  throw _noValue(key);
}

/// [count], the reply of a count, as a number.
int countOf(JSAny? count) =>
    wholeNumberOf(count?.dartify()) ?? (count! as JSNumber).toDartInt;

ReadError _noValue(String key) =>
    ReadError(key, cause: 'the browser returned no value for a stored row');

/// Calls [step] with each record of [store] in [range], in key order, until it
/// answers false. A key cursor walks the keys: a chunk row's value is never
/// read, nor that of a key [wants] refuses, and one value is held at a time. A
/// row the browser gives no value for ends the walk with a [ReadError] (see
/// [rowFrom]), so no step takes it for an absent or an unknown record. An error
/// of [step] is the error of the walk.
Future<void> eachRecord(
  web.IDBObjectStore store,
  web.IDBKeyRange? range,
  bool Function(String recordKey, JSAny value) step, {
  bool Function(String recordKey)? wants,
}) async {
  final request = store.openKeyCursor(range);
  while (true) {
    final cursor = await replyOf(request, '') as web.IDBCursor?;
    if (cursor == null) return;
    final recordKey = (cursor.key! as JSString).toDart;
    if (!chunkRowKey.hasMatch(recordKey) && (wants?.call(recordKey) ?? true)) {
      final value = await rowFrom(store, recordKey);
      if (value != null && !step(recordKey, value)) return;
    }
    cursor.continue_();
  }
}

/// The reply of [request], a request of a transaction that only reads. One
/// that fails is a [ReadError] of [key].
Future<JSAny?> replyOf(web.IDBRequest request, String key) {
  final done = Completer<JSAny?>();
  request.onsuccess = ((web.Event _) {
    if (!done.isCompleted) done.complete(request.result);
  }).toJS;
  request.onerror = ((web.Event _) {
    if (!done.isCompleted) done.completeError(requestFailure(key, request));
  }).toJS;
  return done.future;
}
