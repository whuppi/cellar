import 'dart:async';
import 'dart:js_interop';

import 'package:cellar/src/foundation/event_loop/event_loop.dart';
import 'package:web/web.dart' as web;

// The connections this page holds of each IndexedDB database name.
//
// `close()` lets a connection go only after its last transaction has ended and
// its `complete` or `abort` event has been handled. An open of the name that
// is sent earlier, while another tab's upgrade waits for that connection,
// makes Chrome 156 to 158 lose both: neither the upgrade nor the open is ever
// answered, in any tab. So every open and delete of a name first waits until
// the connections the page closed are gone, and every transaction goes through
// [transactionOn], which counts it.
//
// Safari never sends the `abort` event of a transaction the page aborted when
// its connection is closed before the event is due: the write that waits for
// it, and every open that waits for the connection, would wait for ever. So
// the page aborts through [abortTransaction], and a connection is closed once
// the aborts it was asked for have been reported.

/// One connection the page holds on a database name.
final class _Connection {
  _Connection(this.name, this.db, this.onVersionChange);

  final String name;
  final web.IDBDatabase db;
  final void Function() onVersionChange;
  int running = 0;

  /// The transactions the page aborted whose `abort` event is still due.
  final List<web.IDBTransaction> aborting = [];

  /// Whether the page has let the connection go; [db] itself is closed when
  /// [aborting] is empty.
  bool closed = false;
}

final Map<String, List<_Connection>> _byName = {};

final Map<String, List<Completer<void>>> _waiters = {};

/// Records [db], a connection opened on [name]. Its first `versionchange`
/// closes every connection of [name] that the page holds, then calls each
/// one's [onVersionChange].
void connectionOpened(
  String name,
  web.IDBDatabase db, {
  required void Function() onVersionChange,
}) {
  final list = _byName.putIfAbsent(name, () => []);
  final conn = _Connection(name, db, onVersionChange);
  list.add(conn);
  db.onversionchange = ((web.Event _) => _versionChanged(name)).toJS;
  db.onclose = ((web.Event _) => _browserClosed(conn)).toJS;
}

/// Whether [db] is a connection the page holds and has not closed, by the
/// page or by the browser.
bool isOpenConnection(web.IDBDatabase db) {
  final conn = _connectionOf(db);
  return conn != null && !conn.closed;
}

void _browserClosed(_Connection conn) {
  if (conn.closed) return;
  conn.closed = true;
  if (conn.running == 0) _letGo(conn);
  conn.onVersionChange();
}

/// Closes [db], a connection the page holds, and leaves it to finish the
/// transactions it runs. Nothing waits here; the next open of its name does.
void connectionClosed(web.IDBDatabase db) {
  final conn = _connectionOf(db);
  if (conn == null) {
    db.close();
    return;
  }
  _close(conn);
}

/// Runs `db.transaction` and counts it on [db]'s connection until the
/// transaction completes or aborts.
web.IDBTransaction transactionOn(
  web.IDBDatabase db,
  JSAny stores,
  String mode, [
  web.IDBTransactionOptions? options,
]) {
  final tx = options == null
      ? db.transaction(stores, mode)
      : db.transaction(stores, mode, options);
  final conn = _connectionOf(db);
  if (conn == null) return tx;
  conn.running++;
  var ended = false;
  final done = ((web.Event _) {
    if (ended) return;
    ended = true;
    conn.running--;
    if (conn.aborting.remove(tx)) _closeWhenReported(conn);
    if (conn.closed && conn.running == 0) _letGo(conn);
  }).toJS;
  tx.addEventListener('complete', done);
  tx.addEventListener('abort', done);
  return tx;
}

/// Aborts [tx], and keeps its connection open until the abort is reported.
/// Throws as `IDBTransaction.abort` does when [tx] is finishing already.
void abortTransaction(web.IDBTransaction tx) {
  tx.abort();
  _connectionOf(tx.db)?.aborting.add(tx);
}

void _closeWhenReported(_Connection conn) {
  if (conn.closed && conn.aborting.isEmpty) conn.db.close();
}

/// Whether a connection of [name] that the page closed is not gone yet.
bool hasClosedConnections(String name) =>
    _byName[name]?.any((conn) => conn.closed) ?? false;

/// Completes when no connection of [name] that the page closed is left: each
/// goes one turn of the event loop after its last transaction. When there is
/// none, it completes at once.
Future<void> awaitClosedConnections(String name) async {
  while (hasClosedConnections(name)) {
    final gone = Completer<void>();
    _waiters.putIfAbsent(name, () => []).add(gone);
    await gone.future;
  }
}

void _versionChanged(String name) {
  final open = [
    for (final conn in _byName[name] ?? const <_Connection>[])
      if (!conn.closed) conn,
  ];
  for (final conn in open) {
    _close(conn);
  }
  for (final conn in open) {
    conn.onVersionChange();
  }
}

void _close(_Connection conn) {
  if (conn.closed) return;
  conn.closed = true;
  _closeWhenReported(conn);
  if (conn.running == 0) _letGo(conn);
}

void _letGo(_Connection conn) {
  unawaited(
    eventLoopTurn().then((_) {
      final held = _byName[conn.name];
      held?.remove(conn);
      if (held != null && held.isEmpty) _byName.remove(conn.name);
      for (final gone in _waiters.remove(conn.name) ?? const []) {
        gone.complete();
      }
    }),
  );
}

_Connection? _connectionOf(web.IDBDatabase db) {
  for (final list in _byName.values) {
    for (final conn in list) {
      if (conn.db == db) return conn;
    }
  }
  return null;
}
