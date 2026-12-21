/// A volume copy reproduces every store of a volume whatever its key path: a
/// store with a compound key path and a store with out-of-line keys both come
/// back row for row. Browser-only: it reads the copy through the real database.
/// Invoked ONLY by the web suite.
library;

import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:cellar/backend.dart';
import 'package:cellar/src/backends/indexed_db/indexed_db_backend_web.dart'
    show indexedDbBackendOpening;
import 'package:test/test.dart';
import 'package:web/web.dart' as web;

import '../../harness/timeouts.dart';

/// A row as the browser holds it, with a JS object's fields set one by one.
JSObject _row(Map<String, String> fields) {
  final row = JSObject();
  for (final entry in fields.entries) {
    row.setProperty(entry.key.toJS, entry.value.toJS);
  }
  return row;
}

/// Creates the database [name] the way an engine's database exists before a
/// copy: a store `engine` whose key path is `['a', 'b']`, and a store `plain`
/// with out-of-line keys, one row in each.
Future<void> _seedEngine(String name) async {
  final opened = Completer<web.IDBDatabase>();
  final request = web.window.indexedDB.open(name, 1);
  request.onupgradeneeded = (web.IDBVersionChangeEvent event) {
    final db = request.result as web.IDBDatabase;
    db.createObjectStore(
      'engine',
      web.IDBObjectStoreParameters(
        keyPath: <JSString>['a'.toJS, 'b'.toJS].toJS,
      ),
    );
    db.createObjectStore('plain');
  }.toJS;
  request.onsuccess = (web.Event event) {
    opened.complete(request.result as web.IDBDatabase);
  }.toJS;
  request.onerror = (web.Event event) {
    opened.completeError(StateError('cannot create $name'));
  }.toJS;
  final db = await opened.future;
  final done = Completer<void>();
  final tx = db.transaction(
    <JSString>['engine'.toJS, 'plain'.toJS].toJS,
    'readwrite',
  );
  tx.oncomplete = (web.Event event) {
    done.complete();
  }.toJS;
  tx.objectStore('engine').put(_row({'a': 'x', 'b': 'y', 'v': 'one'}));
  tx.objectStore('plain').put('v1'.toJS, 'k1'.toJS);
  await done.future;
  db.close();
}

/// The rows of [store] in the database [name]: its key path, its keys and its
/// values, read through the real database.
Future<({Object? keyPath, List<Object?> keys, List<Object?> values})>
_readStore(String name, String store) async {
  final opened = Completer<web.IDBDatabase>();
  final request = web.window.indexedDB.open(name);
  request.onsuccess = (web.Event event) {
    opened.complete(request.result as web.IDBDatabase);
  }.toJS;
  request.onerror = (web.Event event) {
    opened.completeError(StateError('cannot open $name'));
  }.toJS;
  final db = await opened.future;
  final objectStore = db.transaction(store.toJS, 'readonly').objectStore(store);
  final keyPath = objectStore.keyPath?.dartify();
  final values = await _all(objectStore.getAll());
  final keys = await _all(objectStore.getAllKeys());
  db.close();
  return (keyPath: keyPath, keys: keys, values: values);
}

Future<List<Object?>> _all(web.IDBRequest request) {
  final done = Completer<List<Object?>>();
  request.onsuccess = (web.Event event) {
    final result = request.result as JSArray<JSAny?>;
    done.complete([for (final value in result.toDart) value?.dartify()]);
  }.toJS;
  request.onerror = (web.Event event) {
    done.completeError(StateError('a read of the store failed'));
  }.toJS;
  return done.future;
}

/// The names of every database the browser holds.
Future<List<String>> _databaseNames() async {
  final infos = await web.window.indexedDB.databases().toDart;
  return [for (final info in infos.toDart) info.name];
}

void runIndexedDbVolumeKeyPathBattery() {
  group('a volume copy reproduces stores of any key path', () {
    var counter = 0;
    late IndexedDbBackend backend;

    setUp(() async {
      backend = IndexedDbBackend(databaseName: 'cellar_keypaths_${counter++}');
      await backend.exists('warm-up');
      await indexedDbBackendOpening(backend);
    });

    tearDown(() async {
      await backend.deletePrefix('');
      await backend.dispose();
    });

    test(
      'every row of a compound-key store and of an out-of-line store is copied',
      () async {
        final source = await backend.capabilities.volumes!.create(
          'db/a',
        ) as VolumeIndexedDb;
        await _seedEngine(source.databaseName);
        final before = await _databaseNames();

        final other = IndexedDbBackend(
          databaseName: 'cellar_keypaths_${counter++}',
        );
        addTearDown(() async {
          await other.deletePrefix('');
          await other.dispose();
        });
        await backend.capabilities.volumes!.copyTo(
          'db/a',
          other.capabilities.volumes!,
          'db/copy',
        );

        final copies = [
          for (final name in await _databaseNames())
            if (!before.contains(name) && name.contains('__volume__')) name,
        ];
        expect(copies, hasLength(1), reason: 'the copy is one new database');
        final copy = copies.single;

        final engine = await _readStore(copy, 'engine');
        expect(engine.keyPath, ['a', 'b']);
        expect(engine.values, [
          {'a': 'x', 'b': 'y', 'v': 'one'},
        ]);

        final plain = await _readStore(copy, 'plain');
        expect(plain.keyPath, isNull);
        expect(plain.keys, ['k1']);
        expect(plain.values, ['v1']);
      },
      timeout: t(60),
    );
  });
}
