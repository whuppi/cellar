/// What this build never touches in IndexedDB: a `reserved` row of a kind it
/// does not know, and an object store it does not know, survive an open and a
/// sweep. Only a clear removes them. A later build writes them by plain
/// IndexedDB calls here.
library;

import 'dart:async';
import 'dart:js_interop';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/src/backends/indexed_db/format/indexed_db_schema.dart';
import 'package:cellar/src/backends/indexed_db/indexed_db_backend_web.dart'
    show indexedDbBackendOpening;
import 'package:test/test.dart';
import 'package:web/web.dart' as web;

import 'indexed_db_helpers.dart';

var _databases = 0;

/// Raises [name] to [version], creating the store [store] and putting [key] in
/// `reserved` with [value]: what a later build leaves behind.
Future<void> _laterBuildWrites(
  String name,
  int version,
  String store,
  String key,
  Uint8List value,
) async {
  final opened = Completer<void>();
  final request = web.window.indexedDB.open(name, version);
  request.onupgradeneeded = ((web.Event _) {
    final db = request.result as web.IDBDatabase;
    db.createObjectStore(store);
    request.transaction!.objectStore('reserved').put(value.toJS, key.toJS);
  }).toJS;
  request.onsuccess = ((web.Event _) {
    (request.result as web.IDBDatabase).close();
    opened.complete();
  }).toJS;
  request.onerror = ((web.Event _) {
    opened.completeError(StateError('the later build of $name failed'));
  }).toJS;
  await opened.future;
}

Future<bool> _hasStore(String name, String store) async {
  final opened = Completer<web.IDBDatabase>();
  final request = web.window.indexedDB.open(name);
  request.onsuccess = ((web.Event _) {
    opened.complete(request.result as web.IDBDatabase);
  }).toJS;
  request.onerror = ((web.Event _) {
    opened.completeError(StateError('the open of $name failed'));
  }).toJS;
  final db = await opened.future;
  final found = db.objectStoreNames.contains(store);
  db.close();
  return found;
}

/// Registers the tests of what this build never touches.
void registerIndexedDbRowUnknownTests() {
  group('IndexedDB: what 2.0.0 never touches', () {
    test('an unknown reserved row and an unknown object store survive an '
        'open and a sweep', () async {
      final name = 'cellar_row_unknown_${_databases++}';
      final seed = IndexedDbBackend(databaseName: name);
      await seed.write('k', Uint8List.fromList([1, 2, 3]));
      await seed.dispose();
      final stranger = Uint8List.fromList([7, 7, 7]);
      await _laterBuildWrites(
        name,
        nextRepairOf(databaseVersionOf(indexedDbSchemaVersion)),
        'futureStore',
        'later/x',
        stranger,
      );

      final backend = IndexedDbBackend(databaseName: name);
      addTearDown(backend.dispose);
      await indexedDbBackendOpening(backend);
      await backend.capabilities.leftovers!.sweep(
        deletionNow: DateTime.utc(2100),
      );

      expect(await backend.read('k'), orderedEquals([1, 2, 3]));
      expect(await rawGet(name, 'reserved', 'later/x'.toJS), isNotNull);
      expect(await _hasStore(name, 'futureStore'), isTrue);
    });
  });
}
