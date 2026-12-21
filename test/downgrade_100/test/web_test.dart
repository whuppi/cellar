/// On the web 1.0.0 meets a store 2.0.0 made (IndexedDB database at version
/// 2 with the four 2.0.0 stores). 1.0.0 opens IndexedDB lazily at version 1
/// on the first operation, the browser refuses with VersionError, and 1.0.0
/// reports its StateError; the store is unchanged. Invoked by
/// `make test-downgrade` (tool/downgrade_law.sh) in Chrome.
@TestOn('browser')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';

import 'package:cellar/cellar.dart';
import 'package:test/test.dart';
import 'package:web/web.dart' as web;

Future<JSAny?> _request(web.IDBRequest request) {
  final done = Completer<JSAny?>();
  request.onsuccess = ((web.Event _) {
    if (!done.isCompleted) done.complete(request.result);
  }).toJS;
  request.onerror = ((web.Event _) {
    if (!done.isCompleted) done.completeError(StateError('request failed'));
  }).toJS;
  return done.future;
}

Future<void> _commit(web.IDBTransaction tx) {
  final done = Completer<void>();
  tx.oncomplete = ((web.Event _) {
    if (!done.isCompleted) done.complete();
  }).toJS;
  tx.onerror = ((web.Event _) {
    if (!done.isCompleted) done.completeError(StateError('transaction failed'));
  }).toJS;
  tx.onabort = ((web.Event _) {
    if (!done.isCompleted) {
      done.completeError(StateError('transaction aborted'));
    }
  }).toJS;
  return done.future;
}

Future<void> _deleteDatabase(String name) async {
  final done = Completer<void>();
  final request = web.window.indexedDB.deleteDatabase(name);
  request.onsuccess = ((web.Event _) {
    if (!done.isCompleted) done.complete();
  }).toJS;
  request.onerror = ((web.Event _) {
    if (!done.isCompleted) done.completeError(StateError('delete failed'));
  }).toJS;
  request.onblocked = ((web.Event _) {
    if (!done.isCompleted) done.complete();
  }).toJS;
  await done.future;
}

Future<web.IDBDatabase> _open(
  String name, {
  int? version,
  void Function(web.IDBDatabase db)? upgrade,
}) {
  final opened = Completer<web.IDBDatabase>();
  final request = version == null
      ? web.window.indexedDB.open(name)
      : web.window.indexedDB.open(name, version);
  request.onupgradeneeded = ((web.Event _) {
    upgrade?.call(request.result as web.IDBDatabase);
  }).toJS;
  request.onsuccess = ((web.Event _) {
    if (!opened.isCompleted) opened.complete(request.result as web.IDBDatabase);
  }).toJS;
  request.onerror = ((web.Event _) {
    if (!opened.isCompleted) opened.completeError(StateError('open failed'));
  }).toJS;
  return opened.future;
}

Future<void> _createStore(String name) async {
  final db = await _open(
    name,
    version: 2,
    upgrade: (db) {
      db.createObjectStore('files');
      db.createObjectStore('objects');
      db.createObjectStore('parts');
      db.createObjectStore('reserved');
    },
  );
  try {
    final tx = db.transaction('objects'.toJS, 'readwrite');
    tx
        .objectStore('objects')
        .put(
          <String, Object?>{
                'size': 3,
                'rev': 'r0',
                'contentType': 'text/plain',
                'metadata': <String, String>{'m': '1'},
                'writtenAt': 1234,
                'generation': '00',
                'lease': '00',
                'partCount': 0,
              }.jsify()
              as JSObject,
          'k'.toJS,
        );
    await _commit(tx);
    final rtx = db.transaction('reserved'.toJS, 'readwrite');
    rtx
        .objectStore('reserved')
        .put(
          <String, Object?>{'v': 2, 'writer': '2.0.0-dev.0'}.jsify()
              as JSObject,
          'format'.toJS,
        );
    await _commit(rtx);
  } finally {
    db.close();
  }
}

Future<Map<String, Object?>> _snapshot(String name) async {
  final db = await _open(name);
  try {
    final names = db.objectStoreNames;
    final stores = [for (var i = 0; i < names.length; i++) names.item(i)!]
      ..sort();
    final rows = <String, Object?>{};
    for (final store in stores) {
      final tx = db.transaction(store.toJS, 'readonly');
      final objectStore = tx.objectStore(store);
      final keysRequest = objectStore.getAllKeys();
      final valuesRequest = objectStore.getAll();
      final keys = ((await _request(keysRequest))! as JSArray<JSAny?>).toDart;
      final values =
          ((await _request(valuesRequest))! as JSArray<JSAny?>).toDart;
      final byKey = <String, Object?>{};
      for (var i = 0; i < keys.length; i++) {
        byKey[jsonEncode(keys[i].dartify())] = jsonEncode(values[i].dartify());
      }
      rows[store] = byKey;
    }
    return {'version': db.version, 'stores': stores, 'rows': rows};
  } finally {
    db.close();
  }
}

Future<void> main() async {
  test('1.0.0 meets a 2.0.0 store: its first use fails with StateError and the '
      'store is unchanged', () async {
    const name = 'cellar_downgrade_100_web';
    const dbName = '${name}__default';
    await _deleteDatabase(dbName);
    addTearDown(() => _deleteDatabase(dbName));
    await _createStore(dbName);
    final before = await _snapshot(dbName);

    final cellar = Cellar(name: name, defaultPartition: 'default');
    await cellar.open();
    // 1.0.0's IndexedDB backend opens lazily, so open() itself returns and
    // the first operation attempts the version 1 open the browser refuses.
    await expectLater(
      cellar.listKeys(''),
      throwsA(
        isA<StateError>().having(
          (error) => error.message,
          'message',
          allOf(
            contains('Failed to open IndexedDB "$dbName"'),
            contains('version (1)'),
            contains('version (2)'),
          ),
        ),
      ),
    );
    await cellar.close();
    final after = await _snapshot(dbName);
    expect(after, before);
  });
}
