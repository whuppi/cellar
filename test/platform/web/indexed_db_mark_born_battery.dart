/// The IndexedDB mark's writing rule: a mark is written when it is
/// missing, and `born` is written once, at the mark's creation. These are
/// checked by plain IndexedDB calls on the raw mark row.
library;

import 'dart:async';
import 'dart:js_interop';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/src/backends/indexed_db/format/indexed_db_schema.dart';
import 'package:cellar/src/backends/indexed_db/format/old_objects_engine.dart'
    show debugBeforeDrain;
import 'package:cellar/src/backends/indexed_db/indexed_db_backend_web.dart'
    show indexedDbBackendSettled;
import 'package:test/test.dart';
import 'package:web/web.dart' as web;

import 'indexed_db_helpers.dart';

var _databases = 0;

Future<Map<String, Object?>> _markOf(String name) async =>
    ((await rawGet(name, 'reserved', 'format'.toJS))!.dartify()! as Map)
        .cast<String, Object?>();

/// Creates [name] at [version] with its `files` store alone, and no mark: the
/// shape a repair meets.
Future<void> _makeFilesAt(String name, int version) async {
  final opened = Completer<void>();
  final request = web.window.indexedDB.open(name, version);
  request.onupgradeneeded = ((web.Event _) {
    (request.result as web.IDBDatabase).createObjectStore('files');
  }).toJS;
  request.onsuccess = ((web.Event _) {
    (request.result as web.IDBDatabase).close();
    opened.complete();
  }).toJS;
  request.onerror = ((web.Event _) {
    opened.completeError(StateError('the make of $name failed'));
  }).toJS;
  await opened.future;
}

Future<void> _deleteRaw(String name) {
  final completer = Completer<void>();
  final request = web.window.indexedDB.deleteDatabase(name);
  request.onsuccess = ((web.Event _) => completer.complete()).toJS;
  request.onerror = ((web.Event _) {
    completer.completeError(StateError('the delete of $name failed'));
  }).toJS;
  return completer.future;
}

/// Registers the tests of the IndexedDB mark's writing rule.
void registerIndexedDbMarkBornTests() {
  group('the IndexedDB mark, writing rule', () {
    test('a database deleted under a live instance gets its mark again at '
        'the next write', () async {
      final name = 'cellar_mark_deleted_${_databases++}';
      final backend = IndexedDbBackend(databaseName: name);
      addTearDown(backend.dispose);
      await backend.write('k', Uint8List.fromList([1]));
      expect(await rawGet(name, 'reserved', 'format'.toJS), isNotNull);

      await _deleteRaw(name);
      await backend.write('k2', Uint8List.fromList([2]));

      final mark = await _markOf(name);
      expect(mark['v'], 2, reason: 'the mark row is missing after a write');
    });

    test('a store created by an instance that never wrote, then written by '
        'another, has born 2', () async {
      final name = 'cellar_mark_born_${_databases++}';
      final created = IndexedDbBackend(databaseName: name);
      await created.exists('');
      await created.dispose();

      final writer = IndexedDbBackend(databaseName: name);
      addTearDown(writer.dispose);
      await writer.write('k', Uint8List.fromList([3]));

      expect((await _markOf(name))['born'], 2);
    });

    test('a repair of a version-2000 store with 1.0.0 rows and no mark finds '
        'every row, drains it, and writes born 1', () async {
      final name = 'cellar_mark_repair_files_${_databases++}';
      await _makeFilesAt(name, databaseVersionOf(indexedDbSchemaVersion));
      await plantPlainOldRecord(name, 'a', Uint8List.fromList([1, 2, 3]));

      // The drain passes by an object that a reader holds, so it starts only
      // when the read of the old object is over.
      final readOver = Completer<void>();
      debugBeforeDrain = () => readOver.future;
      final backend = IndexedDbBackend(databaseName: name);
      addTearDown(() async {
        debugBeforeDrain = null;
        if (!readOver.isCompleted) readOver.complete();
        await backend.dispose();
      });
      expect(await backend.head('a'), isNotNull);
      expect(await backend.read('a'), orderedEquals([1, 2, 3]));
      readOver.complete();
      final listed = await backend.listPage('', limit: 10);
      expect([for (final entry in listed.entries) entry.key], contains('a'));

      await indexedDbBackendSettled(backend);
      expect(await rawAllKeys(name, 'files'), isEmpty);
      await backend.write('w', Uint8List.fromList([9]));
      expect((await _markOf(name))['born'], 1);
    });
  });
}
