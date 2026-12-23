/// Puts the 1.0.0 IndexedDB fixture into a database with plain browser
/// IndexedDB calls; no cellar code runs here.
///
/// How the fixture was made: once, from tag v1.0.0 (commit 4307847) in a
/// scratch worktree. A browser test there wrote five objects (dir/nested,
/// empty, meta, multi, small) through the default 1.0.0 web stack, which was
/// `Cellar(name: ...)` over `IndexedDbBackend` (the chunk layer over the raw
/// IndexedDB store; database `cellar_v1_fixture_default__default`), and the
/// same five through the raw single-record store beneath `IndexedDbBackend`
/// (database `cellar_v1_fixture_bare`, exposed there by a scratch-only
/// accessor). Small was 12 bytes with contentType `text/plain` and metadata
/// `name: small`; multi was 65,636 bytes, two chunks of 64 KiB and 100 bytes,
/// with contentType `application/octet-stream` and metadata `chunks: two`;
/// empty was 0 bytes with metadata `empty: yes`; meta was 50 bytes with
/// metadata `a: 1, b: two words`; dir/nested was 7 bytes. The default stack
/// had no encryptor configured, so no object in it is encrypted. The test
/// then read every record of the `files` store straight through the browser
/// and every object back through 1.0.0, and fixture.dart holds that output.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import 'package:cellar/src/backends/indexed_db/format/indexed_db_schema.dart'
    show databaseVersionOf, indexedDbSchemaVersion;
import 'package:cellar/src/backends/indexed_db/layout/indexed_db_names.dart';
import 'package:web/web.dart' as web;

import '../../fixtures/stores/indexed_db/format_1/at_1.0.0/fixture.dart';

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

JSObject _fileRecordValue(RecordFixture record) => JSObject()
  ..setProperty('body'.toJS, base64Decode(record.bodyBase64).toJS)
  ..setProperty('contentType'.toJS, record.contentType?.toJS)
  ..setProperty(
    'metadata'.toJS,
    record.metadata.map((k, v) => MapEntry(k, v.toJS)).jsify(),
  )
  ..setProperty('writtenAt'.toJS, record.writtenAt.toJS);

/// Creates the database [databaseName] at [store]'s version, with its stores,
/// and puts every record of [store] into `files`, as tag v1.0.0 wrote them.
Future<void> loadStoreFixture(String databaseName, StoreFixture store) async {
  final opened = Completer<web.IDBDatabase>();
  final request = web.window.indexedDB.open(databaseName, store.version);
  request.onupgradeneeded = ((web.IDBVersionChangeEvent event) {
    final db = request.result as web.IDBDatabase;
    for (final name in store.stores) {
      if (!db.objectStoreNames.contains(name)) db.createObjectStore(name);
    }
  }).toJS;
  request.onsuccess = ((web.Event _) {
    if (!opened.isCompleted) opened.complete(request.result as web.IDBDatabase);
  }).toJS;
  request.onerror = ((web.Event _) {
    if (!opened.isCompleted) {
      opened.completeError(StateError('open $databaseName failed'));
    }
  }).toJS;
  final db = await opened.future;
  try {
    final tx = db.transaction('files'.toJS, 'readwrite');
    final files = tx.objectStore('files');
    for (final record in store.records) {
      files.put(_fileRecordValue(record), record.key.toJS);
    }
    await _commit(tx);
  } finally {
    db.close();
  }
}

/// Puts every record of [store] into an existing database's `files` store,
/// without changing its version: a store already made by the current build
/// can hold old-layout records beside its current ones.
Future<void> plantStoreFixture(String databaseName, StoreFixture store) async {
  final opened = Completer<web.IDBDatabase>();
  final request = web.window.indexedDB.open(databaseName);
  request.onsuccess = ((web.Event _) {
    if (!opened.isCompleted) opened.complete(request.result as web.IDBDatabase);
  }).toJS;
  request.onerror = ((web.Event _) {
    if (!opened.isCompleted) {
      opened.completeError(StateError('open $databaseName failed'));
    }
  }).toJS;
  final db = await opened.future;
  try {
    final tx = db.transaction('files'.toJS, 'readwrite');
    final files = tx.objectStore('files');
    for (final record in store.records) {
      files.put(_fileRecordValue(record), record.key.toJS);
    }
    await _commit(tx);
  } finally {
    db.close();
  }
}

/// Puts one current-layout object at [key] in a database that already holds
/// older layouts: upgrades it to the current database version (creating the
/// current stores when missing), then writes its objects row and one part.
Future<void> plantCurrentObject(
  String databaseName, {
  required String key,
  required Uint8List bytes,
  String? contentType,
  Map<String, String> metadata = const {},
  String generation = 'g0',
  DateTime? writtenAt,
}) async {
  final opened = Completer<web.IDBDatabase>();
  final request = web.window.indexedDB.open(
    databaseName,
    databaseVersionOf(indexedDbSchemaVersion),
  );
  request.onupgradeneeded = ((web.IDBVersionChangeEvent event) {
    final db = request.result as web.IDBDatabase;
    for (final name in [
      indexedDbObjectsStore,
      indexedDbPartsStore,
      indexedDbReservedStore,
    ]) {
      if (!db.objectStoreNames.contains(name)) db.createObjectStore(name);
    }
  }).toJS;
  request.onsuccess = ((web.Event _) {
    if (!opened.isCompleted) opened.complete(request.result as web.IDBDatabase);
  }).toJS;
  request.onerror = ((web.Event _) {
    if (!opened.isCompleted) {
      opened.completeError(StateError('open $databaseName failed'));
    }
  }).toJS;
  final db = await opened.future;
  try {
    final when = (writtenAt ?? DateTime.utc(2025, 1, 1)).millisecondsSinceEpoch;
    final tx = db.transaction(
      [indexedDbObjectsStore.toJS, indexedDbPartsStore.toJS].toJS,
      'readwrite',
    );
    tx
        .objectStore(indexedDbObjectsStore)
        .put(
          <String, Object?>{
            'size': bytes.length,
            'contentType': contentType,
            'metadata': metadata,
            'writtenAt': when,
            'generation': generation,
            'lease': 'lease-$key',
            'partCount': 1,
            'crc32': null,
          }.jsify()!,
          key.toJS,
        );
    tx
        .objectStore(indexedDbPartsStore)
        .put(
          web.Blob(<web.BlobPart>[bytes.toJS].toJS),
          <JSAny>[key.toJS, generation.toJS, 0.toJS].toJS,
        );
    await _commit(tx);
  } finally {
    db.close();
  }
}

/// The bytes of one fixture record's body.
Uint8List fixtureRecordBody(RecordFixture record) =>
    base64Decode(record.bodyBase64);
