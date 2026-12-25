import 'dart:async';
import 'dart:js_interop';

import 'package:cellar/src/backends/indexed_db/format/indexed_db_names.dart';
import 'package:cellar/src/backends/indexed_db/format/indexed_db_ranges.dart';
import 'package:cellar/src/backends/indexed_db/format/old_objects_engine.dart'
    show OldObjectsPage;
import 'package:cellar/src/backends/indexed_db/indexed_db_connections.dart';
import 'package:cellar/src/backends/indexed_db/store/idb_connection.dart';
import 'package:cellar/src/backends/indexed_db/store/idb_requests.dart';
import 'package:cellar/src/backends/indexed_db/store/idb_transactions.dart';
import 'package:cellar/src/backends/indexed_db/store/object_rows.dart';
import 'package:cellar/src/backends/indexed_db/store/older_objects.dart';
import 'package:cellar/src/contract/list_page.dart';
import 'package:cellar/src/contract/object_info.dart';

/// Lists the objects.
final class ObjectListing {
  /// Made once by the backend, after the parts it works with.
  ObjectListing({
    required this._connection,
    required this._older,
    required this._rows,
    required this._transactions,
  });
  final IdbConnection _connection;
  final OlderObjects _older;
  final ObjectRows _rows;
  final IdbTransactions _transactions;

  /// What `IndexedDbStore.listPage` does.
  Future<ListPage> listPage(
    String prefix, {
    String? cursor,
    required int limit,
    bool withInfo = false,
  }) async {
    _connection.checkNotDisposed();
    await _older.ensure(prefix);
    return _transactions.read(prefix, () async {
      validatePageLimit(limit);
      final after = cursorKey(cursor, 'r', prefix);
      final rung = _older.engine;
      final db = await _connection.open(prefix);
      final stores = [indexedDbObjectsStore, ...?rung?.spaces];
      final tx = transactionOn(
        db,
        [for (final store in stores) store.toJS].toJS,
        'readonly',
      );
      final objects = tx.objectStore(indexedDbObjectsStore);
      final range = keysUnder(prefix, after: after);
      final keysReq = objects.getAllKeys(range, limit);
      final valuesReq = objects.getAll(range, limit);
      final oldPage = rung == null ? null : Completer<OldObjectsPage>();
      if (oldPage != null) {
        rung!.pageIn(tx, prefix, after: after, limit: limit, into: oldPage);
      }
      // One wait for every request of the transaction: when it aborts, the
      // wait throws the one error, and no request's error goes unheard.
      final replies = await Future.wait<Object?>([
        readRequest(keysReq, prefix),
        readRequest(valuesReq, prefix),
        ?oldPage?.future,
      ]);
      final dartKeys = (replies[0]! as JSArray<JSAny?>).toDart;
      final dartValues = (replies[1]! as JSArray<JSAny?>).toDart;
      final current = <String, ObjectEntry>{};
      for (var i = 0; i < dartKeys.length; i++) {
        final key = (dartKeys[i]! as JSString).toDart;
        final info = _rows.infoOf(_rows.parse(key, dartValues[i]!));
        current[key] = ObjectEntry(
          key: key,
          storedBytes: info.size,
          lastModified: info.lastModified,
          info: withInfo ? info : null,
        );
      }
      final found = oldPage == null ? null : replies[2]! as OldObjectsPage;
      final oldInfo = <String, ObjectInfo>{
        if (found != null)
          for (final object in [...found.scanned, ...found.probed])
            object.key: rung!.infoOf(object),
      };
      final page = mergePageKeys(
        current: current.keys,
        scanned: found?.scanned.map((object) => object.key) ?? const [],
        probed: found?.probed.map((object) => object.key) ?? const [],
        limit: limit,
      );
      return ListPage(
        entries: [
          for (final key in page.keys)
            current[key] ??
                ObjectEntry(
                  key: key,
                  storedBytes: oldInfo[key]!.size,
                  lastModified: oldInfo[key]!.lastModified,
                  info: withInfo ? oldInfo[key] : null,
                ),
        ],
        cursor: page.cursor == null ? null : 'r${page.cursor}',
      );
    });
  }

  /// What `IndexedDbStore.walk` does.
  Stream<ObjectEntry> walk(String prefix, {bool withInfo = false}) async* {
    _connection.checkNotDisposed();
    await _older.ensure(prefix);
    String? cursor;
    do {
      final page = await listPage(
        prefix,
        cursor: cursor,
        limit: 64,
        withInfo: withInfo,
      );
      for (final entry in page.entries) {
        yield entry;
      }
      cursor = page.cursor;
    } while (cursor != null);
  }
}
