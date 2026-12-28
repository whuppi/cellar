/// Raw browser IndexedDB calls for the web tests of the 2.0.0 store shape:
/// reading and planting `objects` and `parts` rows, and planting records of
/// the 1.0.0 `files` layout. Invoked ONLY by the web suite.
library;

import 'dart:async';
import 'dart:js_interop';
import 'dart:typed_data';

import 'package:cellar/backend.dart' show IndexedDbBackend;
import 'package:cellar/src/backends/indexed_db/indexed_db_backend_web.dart'
    show indexedDbBackendSettled;
import 'package:test/test.dart';
import 'package:web/web.dart' as web;

import '../../../tool/compat/web/idb_io.dart';
import '../../batteries/hostile_record_battery.dart';
import '../../harness/damageable_store.dart';
import '../../harness/test_scoped_store.dart';

/// Opens [databaseName] through the browser, runs [body] and closes it.
Future<T> _withDb<T>(
  String databaseName,
  Future<T> Function(web.IDBDatabase db) body,
) async {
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
    return await body(db);
  } finally {
    db.close();
  }
}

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

/// The value at [key] of [store], or null.
Future<JSAny?> rawGet(String databaseName, String store, JSAny key) =>
    _withDb(databaseName, (db) async {
      final tx = db.transaction(store.toJS, 'readonly');
      return _request(tx.objectStore(store).get(key));
    });

/// Puts [value] at [key] of [store] and waits for the commit.
Future<void> rawPut(
  String databaseName,
  String store,
  JSAny key,
  JSAny value,
) => _withDb(databaseName, (db) async {
  final tx = db.transaction(store.toJS, 'readwrite');
  tx.objectStore(store).put(value, key);
  await _commit(tx);
});

/// Deletes [key] from [store] and waits for the commit.
Future<void> rawDelete(String databaseName, String store, JSAny key) =>
    _withDb(databaseName, (db) async {
      final tx = db.transaction(store.toJS, 'readwrite');
      tx.objectStore(store).delete(key);
      await _commit(tx);
    });

/// Every key of [store] in key order.
Future<List<JSAny?>> rawAllKeys(String databaseName, String store) =>
    _withDb(databaseName, (db) async {
      final keys = await _request(
        db.transaction(store.toJS, 'readonly').objectStore(store).getAllKeys(),
      );
      return (keys! as JSArray<JSAny?>).toDart;
    });

/// Every value of [store] in key order.
Future<List<JSAny?>> rawAllValues(String databaseName, String store) =>
    _withDb(databaseName, (db) async {
      final values = await _request(
        db.transaction(store.toJS, 'readonly').objectStore(store).getAll(),
      );
      return (values! as JSArray<JSAny?>).toDart;
    });

/// Every string key of [store] in key order.
Future<List<String>> rawStringKeys(String databaseName, String store) async => [
  for (final key in await rawAllKeys(databaseName, store))
    (key! as JSString).toDart,
];

/// The databases of the bucket [name]: its own, and each one its registry names,
/// which are its volumes and the volumes it still has to remove. A browser that
/// can list its databases is asked, since a list also shows one that no record
/// names.
Future<List<String>> databasesOf(String name) async {
  if (listsDatabases) return databasesNamed(name);
  return [
    name,
    for (final value in await rawAllValues(name, 'reserved'))
      if (value.dartify() case {'name': final String volume}) volume,
  ];
}

/// Every object record key, in key order.
Future<List<String>> rawObjectKeys(String databaseName) =>
    rawStringKeys(databaseName, 'objects');

/// The object record at [key] as a Dart map, or null.
Future<Map<String, Object?>?> rawObjectRecord(
  String databaseName,
  String key,
) async {
  final value = await rawGet(databaseName, 'objects', key.toJS);
  if (value == null) return null;
  return (value.dartify()! as Map).cast<String, Object?>();
}

/// An IndexedDB store whose records a test can damage.
DamageableStore damageableIndexedDb(String databaseName) => (
  backend: endsWithTest(IndexedDbBackend(databaseName: databaseName)),
  damage: (key, how) async {
    final record = (await rawObjectRecord(databaseName, key))!;
    await rawPut(
      databaseName,
      'objects',
      key.toJS,
      how == RecordDamage.whole
          ? 'not a record'.toJS
          : (record..remove('partCount')).jsify()!,
    );
  },
  partsHeld: () async => (await rawPartRows(databaseName)).length,
);

/// [value] with the two marks of the hostile table as values of a row.
Object? _hostileValue(Object? value) {
  if (identical(value, hostileInfinity)) return double.infinity;
  if (identical(value, hostileDeepList)) {
    return [
      [<Object?>[]],
    ];
  }
  if (value is! Map) return value;
  return {
    for (final entry in value.entries) entry.key: _hostileValue(entry.value),
  };
}

/// An IndexedDB store whose object rows a test can rewrite field by field.
HostileStore hostileIndexedDb(String databaseName) => (
  backend: endsWithTest(IndexedDbBackend(databaseName: databaseName)),
  change: (key, change) async {
    final row = change((await rawObjectRecord(databaseName, key))!);
    await rawPut(
      databaseName,
      'objects',
      key.toJS,
      _hostileValue(row).jsify()!,
    );
  },
);

/// Every part row key of [databaseName] as `[key, generation, index]`, in key
/// order.
Future<List<List<Object?>>> rawPartRows(String databaseName) async => [
  for (final key in await rawAllKeys(databaseName, 'parts'))
    [
      ...((key!.dartify()! as List).cast<Object?>().take(2)),
      ((key.dartify()! as List)[2]! as num).toInt(),
    ],
];

/// Every part of [databaseName] in key order, as a Blob.
Future<List<web.Blob>> rawPartBlobs(String databaseName) async => [
  for (final value in await rawAllValues(databaseName, 'parts'))
    blobOfPart(value!),
];

/// The value of a part row as a Blob: a small part is stored as its bytes.
web.Blob blobOfPart(JSAny value) => value.isA<web.Blob>()
    ? value as web.Blob
    : web.Blob(<web.BlobPart>[value as JSUint8Array].toJS);

Future<Uint8List> blobBytesOf(web.Blob blob) async =>
    (await blob.arrayBuffer().toDart).toDart.asUint8List();

/// The bytes of the part row `[key, generation, index]`.
Future<Uint8List> rawPartBytes(
  String databaseName,
  String key,
  String generation,
  int index,
) async {
  final value = await rawGet(
    databaseName,
    'parts',
    <JSAny>[key.toJS, generation.toJS, index.toJS].toJS,
  );
  if (value == null) {
    throw StateError('part [$key, $generation, $index] missing');
  }
  return blobBytesOf(blobOfPart(value));
}

/// Puts [bytes] as the part row `[key, generation, index]`.
Future<void> rawPutPart(
  String databaseName,
  String key,
  String generation,
  int index,
  Uint8List bytes,
) => rawPut(
  databaseName,
  'parts',
  <JSAny>[key.toJS, generation.toJS, index.toJS].toJS,
  web.Blob(<web.BlobPart>[bytes.toJS].toJS),
);

/// Deletes the part row `[key, generation, index]`.
Future<void> rawDeletePart(
  String databaseName,
  String key,
  String generation,
  int index,
) => rawDelete(
  databaseName,
  'parts',
  <JSAny>[key.toJS, generation.toJS, index.toJS].toJS,
);

/// The stored size of every part of generation [generation] of [key], in index
/// order.
Future<List<int>> rawPartSizes(
  String databaseName,
  String key,
  String generation,
) async {
  final out = <int>[];
  for (var index = 0; ; index++) {
    final value = await rawGet(
      databaseName,
      'parts',
      <JSAny>[key.toJS, generation.toJS, index.toJS].toJS,
    );
    if (value == null) return out;
    out.add(blobOfPart(value).size);
  }
}

/// Flips one byte in the last stored part of [key] and changes nothing else.
Future<void> flipStoredBodyByte(String databaseName, String key) async {
  final record = await rawObjectRecord(databaseName, key);
  if (record == null) throw StateError('$key has no record');
  final generation = record['generation']! as String;
  final index = (record['partCount']! as num).toInt() - 1;
  final bytes = await rawPartBytes(databaseName, key, generation, index);
  bytes[bytes.length ~/ 2] ^= 0xFF;
  await rawPutPart(databaseName, key, generation, index, bytes);
}

/// Sets the object [key]'s `writtenAt` to [when], keeping its bytes, metadata
/// and etag.
Future<void> restampObjectRecord(
  String databaseName,
  String key,
  DateTime when,
) async {
  final record = await rawObjectRecord(databaseName, key);
  if (record == null) throw StateError('$key has no record');
  record['writtenAt'] = when.toUtc().millisecondsSinceEpoch;
  await rawPut(databaseName, 'objects', key.toJS, record.jsify() as JSObject);
}

/// Throws a [StateError] naming the difference when the store of
/// [databaseName] holds anything beyond what its object records name: the
/// parts of each recorded generation and part count, and nothing else.
Future<void> expectIndexedDbNoResidue(String databaseName) async {
  final expected = <String>{};
  for (final key in await rawObjectKeys(databaseName)) {
    final record = await rawObjectRecord(databaseName, key);
    if (record == null) continue;
    final generation = record['generation']! as String;
    final partCount = (record['partCount']! as num).toInt();
    for (var i = 0; i < partCount; i++) {
      expected.add('$key\u0000$generation\u0000$i');
    }
  }
  final actual = <String>{
    for (final row in await rawPartRows(databaseName))
      '${row[0]}\u0000${row[1]}\u0000${row[2]}',
  };
  if (expected.length != actual.length || !expected.containsAll(actual)) {
    throw StateError('residue: expected parts $expected, found $actual');
  }
}

/// Waits until the 1.0.0 `files` store of [databaseName] holds no record,
/// after [backend] (and [other]) have settled.
Future<void> waitForOldStoreDrained(
  String databaseName,
  IndexedDbBackend backend, [
  IndexedDbBackend? other,
]) async {
  await indexedDbBackendSettled(backend);
  if (other != null) await indexedDbBackendSettled(other);
  expect(await rawAllKeys(databaseName, 'files'), isEmpty);
}

/// Creates [databaseName] the way tag v1.0.0 made it: version 1 with its `files`
/// store alone. A test plants its 1.0.0 rows here, before any build opens it:
/// the first open by this build upgrades it, and its mark says born 1 by the
/// real path.
Future<void> makeOldStore(String databaseName) async {
  final opened = Completer<void>();
  final request = web.window.indexedDB.open(databaseName, 1);
  request.onupgradeneeded = ((web.Event _) {
    (request.result as web.IDBDatabase).createObjectStore('files');
  }).toJS;
  request.onsuccess = ((web.Event _) {
    (request.result as web.IDBDatabase).close();
    opened.complete();
  }).toJS;
  request.onerror = ((web.Event _) {
    opened.completeError(StateError('the make of $databaseName failed'));
  }).toJS;
  await opened.future;
}

/// Creates the 2.0.0 stores of [databaseName] without writing a record, so a
/// test can plant records straight through the browser.
Future<void> ensureStoreSchema(String databaseName) async {
  final backend = endsWithTest(IndexedDbBackend(databaseName: databaseName));
  try {
    await backend.exists('');
  } finally {
    await backend.dispose();
  }
}

JSObject _fileRecord({
  required Uint8List body,
  required String? contentType,
  required Map<String, String> metadata,
  required DateTime writtenAt,
}) =>
    <String, Object?>{
          'body': body.toJS,
          'contentType': contentType,
          'metadata': metadata
              .map((key, value) => MapEntry(key, value.toJS))
              .jsify(),
          'writtenAt': writtenAt.millisecondsSinceEpoch.toJS,
        }.jsify()
        as JSObject;

/// Puts at [key] of the 1.0.0 `files` store a plain record: its body in the
/// record itself, with `writtenAt` and no `chunkCount` in its metadata.
Future<void> plantPlainOldRecord(
  String databaseName,
  String key,
  Uint8List bytes, {
  DateTime? writtenAt,
}) => rawPut(
  databaseName,
  'files',
  key.toJS,
  _fileRecord(
    body: bytes,
    contentType: null,
    metadata: const {},
    writtenAt: writtenAt ?? DateTime.utc(2024, 5, 6, 7, 8, 9),
  ),
);

/// Puts in the 1.0.0 `files` store the records of [key] as its chunk layer
/// left them: chunks `key__g<generation>__c<i>` and the manifest that names
/// them.
///
/// Each chunk is a list of its own, as the streamed write of 1.0.0 stored it.
/// With [asViews] each is a view of [bytes], as its `write` of a whole list
/// stored it. A browser stores the whole buffer behind a view, so that is for
/// small objects alone: 512 views of a 32 MiB list take 16 GiB of disk.
Future<void> plantOldChunkedObject(
  String databaseName,
  String key,
  Uint8List bytes, {
  int generation = 0,
  int chunkSize = 64 * 1024,
  DateTime? writtenAt,
  String? contentType,
  Map<String, String> metadata = const {},
  bool asViews = false,
}) async {
  final when = writtenAt ?? DateTime.utc(2024, 5, 6, 7, 8, 9);
  final count = bytes.isEmpty ? 0 : (bytes.length + chunkSize - 1) ~/ chunkSize;
  for (var i = 0; i < count; i++) {
    final start = i * chunkSize;
    final end = start + chunkSize < bytes.length
        ? start + chunkSize
        : bytes.length;
    await rawPut(
      databaseName,
      'files',
      '${key}__g${generation}__c$i'.toJS,
      _fileRecord(
        body: asViews
            ? Uint8List.sublistView(bytes, start, end)
            : bytes.sublist(start, end),
        contentType: null,
        metadata: const {},
        writtenAt: when,
      ),
    );
  }
  await rawPut(
    databaseName,
    'files',
    '${key}__manifest'.toJS,
    _fileRecord(
      body: Uint8List(0),
      contentType: contentType,
      metadata: {
        ...metadata,
        'generation': '$generation',
        'chunkCount': '$count',
        'totalSize': '${bytes.length}',
      },
      writtenAt: when,
    ),
  );
}
