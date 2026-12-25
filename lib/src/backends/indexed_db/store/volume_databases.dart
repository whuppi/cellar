import 'dart:async';
import 'dart:js_interop';

import 'package:cellar/src/backends/indexed_db/indexed_db_connections.dart';
import 'package:cellar/src/backends/indexed_db/indexed_db_door.dart';
import 'package:cellar/src/backends/indexed_db/store/idb_connection.dart';
import 'package:cellar/src/backends/indexed_db/store/idb_requests.dart';
import 'package:cellar/src/contract/durability.dart';
import 'package:cellar/src/contract/errors.dart';
import 'package:web/web.dart' as web;

/// Opens the database [name] when it exists, or answers null without creating
/// it. Cellar's volume record is the only truth about whether its volume
/// exists; a fresh open (`oldVersion == 0`) aborts so nothing is made.
Future<web.IDBDatabase?> _openExistingDatabase(String name, String key) async {
  await awaitClosedConnections(name);
  final completer = Completer<web.IDBDatabase?>();
  final web.IDBOpenDBRequest request;
  try {
    request = indexedDb.open(name);
  } catch (error) {
    return Future<web.IDBDatabase?>.error(
      IdbConnection.openFailure(error, key),
    );
  }
  var missing = false;
  request.onupgradeneeded = ((web.IDBVersionChangeEvent event) {
    if (event.oldVersion != 0) return;
    missing = true;
    request.transaction?.abort();
  }).toJS;
  request.onsuccess = guarded(
    completer,
    (f) => IdbConnection.openFailure(f, key),
    (web.Event event) {
      final db = request.result as web.IDBDatabase;
      connectionOpened(name, db, onVersionChange: () {});
      completer.complete(db);
    },
  ).toJS;
  request.onerror = ((web.Event event) {
    if (missing) {
      if (!completer.isCompleted) completer.complete(null);
      return;
    }
    if (!completer.isCompleted) {
      completer.completeError(IdbConnection.openFailure(request.error, key));
    }
  }).toJS;
  return completer.future;
}

/// The bytes of the values in the database [name], the volume of [key].
Future<int> volumeDbSize(String name, String key) async {
  final db = await _openExistingDatabase(name, key);
  if (db == null) return 0;
  try {
    return await readTyped(key, () async {
      var total = 0;
      for (final store in _storeNames(db)) {
        total += await _sumStoreBytes(db, store, key);
      }
      return total;
    });
  } finally {
    connectionClosed(db);
  }
}

class _StoreSchema {
  const _StoreSchema({
    required this.name,
    required this.keyPath,
    required this.autoIncrement,
    required this.indexes,
  });

  final String name;
  final JSAny? keyPath;
  final bool autoIncrement;
  final List<_IndexSchema> indexes;

  bool get hasInlineKeys => keyPath != null;
}

class _IndexSchema {
  const _IndexSchema({
    required this.name,
    required this.keyPath,
    required this.unique,
    required this.multiEntry,
  });

  final String name;
  final JSAny keyPath;
  final bool unique;
  final bool multiEntry;
}

class _DatabaseSchema {
  const _DatabaseSchema({required this.version, required this.stores});

  final int version;
  final List<_StoreSchema> stores;
}

class _StoredRecord {
  const _StoredRecord({required this.key, required this.value});

  final JSAny? key;
  final JSAny? value;
}

/// Copies a volume database whole, schema and records, into a new one.
Future<void> copyVolumeDb(
  String source,
  String sourceKey,
  String dest,
  String destKey,
  Durability durability, {
  required MayChange leave,
  required Future<MayChange> Function(web.IDBDatabase volume) volumeYes,
}) async {
  final from = await _openExistingDatabase(source, sourceKey);
  if (from == null) return;
  final _DatabaseSchema schema;
  final records = <String, List<_StoredRecord>>{};
  try {
    schema = await readTyped(sourceKey, () async {
      final read = _readSchema(from);
      if (read.stores.isNotEmpty) {
        records.addAll(
          await _readAllStores(from, [
            for (final s in read.stores) s.name,
          ], sourceKey),
        );
      }
      return read;
    });
  } finally {
    connectionClosed(from);
  }

  final to = await _createDatabase(leave, dest, schema, destKey);
  try {
    final write = await volumeYes(to);
    for (final store in schema.stores) {
      await _writeAllRecords(
        write,
        store,
        records[store.name]!,
        destKey,
        durability,
      );
    }
  } finally {
    connectionClosed(to);
  }
}

_DatabaseSchema _readSchema(web.IDBDatabase db) {
  final names = _storeNames(db);
  if (names.isEmpty) {
    return _DatabaseSchema(version: db.version, stores: const []);
  }

  final tx = transactionOn(
    db,
    names.map((name) => name.toJS).toList().toJS,
    'readonly',
  );
  final stores = <_StoreSchema>[];
  for (final name in names) {
    final store = tx.objectStore(name);
    final indexes = <_IndexSchema>[];
    for (final indexName in _stringList(store.indexNames)) {
      final index = store.index(indexName);
      indexes.add(
        _IndexSchema(
          name: indexName,
          keyPath: index.keyPath!,
          unique: index.unique,
          multiEntry: index.multiEntry,
        ),
      );
    }
    stores.add(
      _StoreSchema(
        name: name,
        keyPath: store.keyPath,
        autoIncrement: store.autoIncrement,
        indexes: indexes,
      ),
    );
  }
  return _DatabaseSchema(version: db.version, stores: stores);
}

Future<web.IDBDatabase> _createDatabase(
  MayChange leave,
  String name,
  _DatabaseSchema schema,
  String key,
) async {
  await awaitClosedConnections(name);
  final completer = Completer<web.IDBDatabase>();
  StorageError failed(Object? failure) => mapWriteFailure(key, failure);
  final web.IDBOpenDBRequest request;
  try {
    request = openAtVersion(leave, name, schema.version);
  } catch (error) {
    return Future<web.IDBDatabase>.error(failed(error));
  }
  var created = false;
  request.onupgradeneeded = guarded(completer, failed, (
    web.IDBVersionChangeEvent event,
  ) {
    created = true;
    final db = request.result as web.IDBDatabase;
    for (final store in schema.stores) {
      checkIndexedDbStore(name, store.name, call: 'createObjectStore');
      final created = db.createObjectStore(
        store.name,
        web.IDBObjectStoreParameters(
          keyPath: store.keyPath,
          autoIncrement: store.autoIncrement,
        ),
      );
      for (final index in store.indexes) {
        created.createIndex(
          index.name,
          index.keyPath,
          web.IDBIndexParameters(
            unique: index.unique,
            multiEntry: index.multiEntry,
          ),
        );
      }
    }
  }, onFailure: () => request.transaction?.abort()).toJS;
  request.onsuccess = guarded(completer, failed, (web.Event event) {
    final db = request.result as web.IDBDatabase;
    // A database that stands at the copy's version already is kept only when
    // it holds the source's stores: nothing is created in it, and no record is
    // written into a database of another shape.
    final names = db.objectStoreNames;
    if (!created &&
        (names.length != schema.stores.length ||
            !schema.stores.every((store) => names.contains(store.name)))) {
      db.close();
      completer.completeError(
        WriteError(
          key,
          cause:
              'the copy destination $name stands at version ${schema.version} '
              'without the stores of the source',
        ),
      );
      return;
    }
    connectionOpened(name, db, onVersionChange: () {});
    completer.complete(db);
  }).toJS;
  request.onerror = guarded(completer, failed, (web.Event event) {
    completer.completeError(
      failed(request.error ?? 'Failed to create IndexedDB "$name"'),
    );
  }).toJS;
  return completer.future;
}

/// Reads every record of every store in [storeNames] of [db] in one read-only
/// transaction, so the copy is one snapshot of the volume.
Future<Map<String, List<_StoredRecord>>> _readAllStores(
  web.IDBDatabase db,
  List<String> storeNames,
  String key,
) {
  final tx = transactionOn(
    db,
    [for (final s in storeNames) s.toJS].toJS,
    'readonly',
  );
  final out = <String, List<_StoredRecord>>{};
  final completer = Completer<Map<String, List<_StoredRecord>>>();
  StorageError failed(Object? failure) => mapReadFailure(key, failure);
  var next = 0;

  void openNext() {
    if (next == storeNames.length) {
      completer.complete(out);
      return;
    }
    final storeName = storeNames[next];
    final records = <_StoredRecord>[];
    out[storeName] = records;
    final request = tx.objectStore(storeName).openCursor();
    request.onsuccess = guarded(completer, failed, (web.Event event) {
      final cursor = request.result;
      if (cursor == null) {
        next++;
        openNext();
        return;
      }
      final valueCursor = cursor as web.IDBCursorWithValue;
      records.add(
        _StoredRecord(key: valueCursor.key, value: valueCursor.value),
      );
      valueCursor.continue_();
    }).toJS;
    request.onerror = guarded(completer, failed, (web.Event event) {
      completer.completeError(failed(request.error ?? 'the cursor failed'));
    }).toJS;
  }

  openNext();
  return completer.future;
}

Future<void> _writeAllRecords(
  MayChange leave,
  _StoreSchema store,
  List<_StoredRecord> records,
  String key,
  Durability durability,
) {
  if (records.isEmpty) return Future<void>.value();

  return commit(
    leave,
    [store.name],
    key,
    (tx) {
      for (final record in records) {
        tx.putCopied(
          store.name,
          record.value,
          store.hasInlineKeys ? null : record.key!,
        );
      }
    },
    durability: durability,
    failed: mapWriteFailure,
  );
}

Future<int> _sumStoreBytes(web.IDBDatabase db, String storeName, String key) {
  final tx = transactionOn(db, storeName.toJS, 'readonly');
  final request = tx.objectStore(storeName).openCursor();

  var total = 0;
  final completer = Completer<int>();
  StorageError failed(Object? failure) => mapReadFailure(key, failure);
  request.onsuccess = guarded(completer, failed, (web.Event event) {
    final cursor = request.result;
    if (cursor == null) {
      completer.complete(total);
      return;
    }
    final valueCursor = cursor as web.IDBCursorWithValue;
    total += _valueByteLength(valueCursor.value);
    valueCursor.continue_();
  }).toJS;
  request.onerror = guarded(completer, failed, (web.Event event) {
    completer.completeError(failed(request.error ?? 'the cursor failed'));
  }).toJS;
  return completer.future;
}

int _valueByteLength(JSAny? value) {
  if (value == null) return 0;
  if (value.isA<JSArrayBuffer>()) {
    return (value as JSArrayBuffer).toDart.lengthInBytes;
  }
  if (_isArrayBufferView(value)) return (value as _ArrayBufferView).byteLength;
  if (value.isA<JSString>()) return (value as JSString).toDart.length * 2;
  return 0;
}

List<String> _storeNames(web.IDBDatabase db) =>
    _stringList(db.objectStoreNames);

List<String> _stringList(web.DOMStringList list) => [
  for (var i = 0; i < list.length; i++) list.item(i)!,
];

@JS('ArrayBuffer.isView')
external bool _isArrayBufferView(JSAny value);

@JS()
extension type _ArrayBufferView._(JSObject _) implements JSObject {
  external int get byteLength;
}
