// The browser side of the IndexedDB dump: reads databases into the core's dump
// form, and writes a dump back. It imports the browser APIs and the core, never
// cellar.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import 'package:web/web.dart' as web;

import '../core/idb_dump.dart';

/// The dump of the databases [names] as UTF-8 bytes of the document. A database
/// that does not exist is left out. Each database is opened at its current
/// version, without an upgrade.
Future<Uint8List> dumpDatabases(List<String> names) async {
  final databases = <DumpDatabase>[];
  for (final name in names) {
    final database = await _openExisting(name);
    if (database == null) continue;
    final stores = <DumpStore>[];
    for (final storeName in _names(database.objectStoreNames)) {
      stores.add(await _readStore(database, storeName));
    }
    databases.add(
      DumpDatabase(name: name, version: database.version, stores: stores),
    );
    database.close();
  }
  return Uint8List.fromList(utf8.encode(encodeIdbDump(databases)));
}

/// Deletes each database named in [names]; a name that does not exist is not an
/// error.
Future<void> deleteDatabases(List<String> names) async {
  for (final name in names) {
    await _deleteDatabase(name);
  }
}

/// Whether the origin has a database named [name]. The open that looks waits
/// behind every open and delete of the name that was asked for before it, so it
/// sees what they left; it creates nothing.
Future<bool> databaseExists(String name) async {
  final database = await _openExisting(name);
  database?.close();
  return database != null;
}

/// Whether this browser can list its databases. Firefox before 126 cannot.
bool get listsDatabases => (web.window.indexedDB as JSObject).has('databases');

/// The IndexedDB databases of the origin that are [name] or begin with `name__`
/// (the databases of one run: its own, its default partition and its volumes).
/// Only a browser that [listsDatabases] can answer.
Future<List<String>> databasesNamed(String name) async {
  final infos = await web.window.indexedDB.databases().toDart;
  return [
    for (final info in infos.toDart)
      if (info.name == name || info.name.startsWith('${name}__')) info.name,
  ];
}

/// Every IndexedDB database of the origin. Only a browser that [listsDatabases]
/// can answer, and Firefox 126 does not while a delete is blocked.
Future<List<String>> allDatabases() async {
  final infos = await web.window.indexedDB.databases().toDart;
  return [for (final info in infos.toDart) info.name];
}

/// Deletes each database named in [document] that exists, then creates it with
/// its recorded version, stores and indexes, and puts its rows. Returns once
/// every transaction has committed.
Future<void> loadDatabases(Uint8List document) async {
  final text = utf8.decode(document);
  for (final database in decodeIdbDump(text)) {
    await _deleteDatabase(database.name);
    final opened = await _createDatabase(database);
    final stores = [for (final store in database.stores) store.name];
    final tx = opened.transaction(
      [for (final name in stores) name.toJS].toJS,
      'readwrite',
    );
    final done = Completer<void>();
    tx.oncomplete = ((web.Event _) {
      if (!done.isCompleted) done.complete();
    }).toJS;
    tx.onerror = ((web.Event _) {
      if (!done.isCompleted) done.completeError(StateError('load failed'));
    }).toJS;
    for (final store in database.stores) {
      final objectStore = tx.objectStore(store.name);
      for (final row in store.rows) {
        final value = _toJs(row.value);
        if (store.keyPath == null) {
          objectStore.put(value, _toJs(row.key));
        } else {
          objectStore.put(value);
        }
      }
    }
    await done.future;
    opened.close();
  }
}

/// The names of a DOM string list, in order.
List<String> _names(web.DOMStringList list) => [
  for (var i = 0; i < list.length; i++) list.item(i)!,
];

/// The database [name] at its current version, or null when there is none. A
/// missing database would be created by an open, so that upgrade is aborted.
Future<web.IDBDatabase?> _openExisting(String name) {
  final opened = Completer<web.IDBDatabase?>();
  final request = web.window.indexedDB.open(name);
  var missing = false;
  request.onupgradeneeded = ((web.Event _) {
    missing = true;
    request.transaction!.abort();
  }).toJS;
  request.onsuccess = ((web.Event _) {
    if (!opened.isCompleted) {
      opened.complete(missing ? null : request.result as web.IDBDatabase);
    }
  }).toJS;
  request.onerror = ((web.Event _) {
    if (!opened.isCompleted) opened.complete(null);
  }).toJS;
  return opened.future;
}

Future<void> _deleteDatabase(String name) {
  final done = Completer<void>();
  final request = web.window.indexedDB.deleteDatabase(name);
  request.onsuccess = ((web.Event _) {
    if (!done.isCompleted) done.complete();
  }).toJS;
  request.onerror = ((web.Event _) {
    if (!done.isCompleted) done.completeError(StateError('delete $name'));
  }).toJS;
  return done.future;
}

/// Creates [database] at its recorded version, with its stores and indexes in
/// the one upgrade.
Future<web.IDBDatabase> _createDatabase(DumpDatabase database) {
  final opened = Completer<web.IDBDatabase>();
  final request = web.window.indexedDB.open(database.name, database.version);
  request.onupgradeneeded = ((web.Event _) {
    final db = request.result as web.IDBDatabase;
    for (final store in database.stores) {
      final objectStore = db.createObjectStore(
        store.name,
        web.IDBObjectStoreParameters(
          keyPath: _keyPathToJs(store.keyPath),
          autoIncrement: store.autoIncrement,
        ),
      );
      for (final index in store.indexes) {
        objectStore.createIndex(
          index.name,
          _keyPathToJs(index.keyPath)!,
          web.IDBIndexParameters(
            unique: index.unique,
            multiEntry: index.multiEntry,
          ),
        );
      }
    }
  }).toJS;
  request.onsuccess = ((web.Event _) {
    if (!opened.isCompleted) opened.complete(request.result as web.IDBDatabase);
  }).toJS;
  request.onerror = ((web.Event _) {
    if (!opened.isCompleted) {
      opened.completeError(StateError('create ${database.name}'));
    }
  }).toJS;
  return opened.future;
}

/// One store with its options, its indexes and every row in key order.
Future<DumpStore> _readStore(web.IDBDatabase database, String name) async {
  final tx = database.transaction(name.toJS, 'readonly');
  final store = tx.objectStore(name);
  final indexes = <DumpIndex>[];
  for (final indexName in _names(store.indexNames)) {
    final index = store.index(indexName);
    indexes.add(
      DumpIndex(
        name: indexName,
        keyPath: _keyPathFromJs(index.keyPath),
        unique: index.unique,
        multiEntry: index.multiEntry,
      ),
    );
  }
  final raw = await _cursorRows(store);
  final rows = <DumpRow>[
    for (final pair in raw)
      DumpRow(await _fromJs(pair.$1), await _fromJs(pair.$2)),
  ];
  return DumpStore(
    name: name,
    keyPath: _keyPathFromJs(store.keyPath),
    autoIncrement: store.autoIncrement,
    indexes: indexes,
    rows: rows,
  );
}

/// The key and value JS objects of every row of [store], in key order.
Future<List<(JSAny?, JSAny?)>> _cursorRows(web.IDBObjectStore store) {
  final done = Completer<List<(JSAny?, JSAny?)>>();
  final rows = <(JSAny?, JSAny?)>[];
  final request = store.openCursor();
  request.onsuccess = ((web.Event _) {
    final cursor = request.result as web.IDBCursorWithValue?;
    if (cursor == null) {
      if (!done.isCompleted) done.complete(rows);
      return;
    }
    rows.add((cursor.key, cursor.value));
    cursor.continue_();
  }).toJS;
  request.onerror = ((web.Event _) {
    if (!done.isCompleted) done.completeError(StateError('read ${store.name}'));
  }).toJS;
  return done.future;
}

/// The core's value of a JS value: text, a number, a bool, null, an array, a
/// plain map, or a Blob with its bytes. Anything else is refused by the encoder.
Future<Object?> _fromJs(JSAny? value) async {
  if (value == null) return null;
  if (value.isA<JSString>()) return (value as JSString).toDart;
  if (value.isA<JSNumber>()) return (value as JSNumber).toDartDouble;
  if (value.isA<JSBoolean>()) return (value as JSBoolean).toDart;
  if (value.isA<web.Blob>()) {
    final blob = value as web.Blob;
    final buffer = await blob.arrayBuffer().toDart;
    return IdbBlob(buffer.toDart.asUint8List(), blob.type);
  }
  if (value.isA<JSUint8Array>()) return (value as JSUint8Array).toDart;
  if (value.isA<JSArray<JSAny?>>()) {
    final items = (value as JSArray<JSAny?>).toDart;
    return [for (final item in items) await _fromJs(item)];
  }
  return (value as JSObject).dartify();
}

/// The JS value of a core value, for a put.
JSAny? _toJs(Object? value) {
  if (value == null) return null;
  if (value is String) return value.toJS;
  if (value is bool) return value.toJS;
  if (value is Uint8List) return value.toJS;
  if (value is num) return value.toDouble().toJS;
  if (value is IdbBlob) {
    return web.Blob(
      [value.bytes.toJS].toJS,
      web.BlobPropertyBag(type: value.type),
    );
  }
  if (value is List) {
    return [for (final item in value) _toJs(item)].toJS;
  }
  if (value is Map) {
    final object = JSObject();
    for (final entry in value.entries) {
      object.setProperty((entry.key as String).toJS, _toJs(entry.value));
    }
    return object;
  }
  throw StateError('${value.runtimeType} is not a type cellar stores');
}

JSAny? _keyPathToJs(Object? keyPath) {
  if (keyPath == null) return null;
  if (keyPath is String) return keyPath.toJS;
  return [for (final part in keyPath as List<Object?>) (part! as String).toJS]
      .toJS;
}

Object? _keyPathFromJs(JSAny? keyPath) {
  if (keyPath == null) return null;
  if (keyPath.isA<JSString>()) return (keyPath as JSString).toDart;
  return [
    for (final part in (keyPath as JSArray<JSString>).toDart) part.toDart,
  ];
}
