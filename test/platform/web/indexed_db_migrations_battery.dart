/// The IndexedDB 1.0.0 data rung's walls in a real browser: the fixture of
/// every released stack opens and reads byte for byte (G3), the ladder is
/// whole (G4), a fault at every write leaves every object whole (G5), a new
/// store runs no rung (G7), and plain records and unknown record shapes keep
/// their laws. Invoked ONLY by the web suite.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:math';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/src/backends/indexed_db/browser/web_locks_coordination.dart'
    show generationLockName, globalLockManager, holdLock;
import 'package:cellar/src/backends/indexed_db/format/indexed_db_ladder.dart'
    show indexedDbLadderProbes, indexedDbReaders, openOldObjects;
import 'package:cellar/src/backends/indexed_db/format/indexed_db_names.dart';
import 'package:cellar/src/backends/indexed_db/format/indexed_db_schema.dart'
    show
        indexedDbSchemaRungLog,
        indexedDbSchemaRungVersions,
        indexedDbSchemaVersion;
import 'package:cellar/src/backends/indexed_db/format/from_1/indexed_db_from_1_reader.dart'
    show IndexedDbFrom1Reader;
import 'package:cellar/src/backends/indexed_db/format/indexed_db_sizes.dart'
    show bodyPartSize;
import 'package:cellar/src/backends/indexed_db/format/from_1/indexed_db_from_1_records.dart'
    show bodyOf;
import 'package:cellar/src/backends/indexed_db/format/old_objects.dart'
    show OldObject, OldObjectReader, OldTx;
import 'package:cellar/src/backends/indexed_db/format/old_objects_engine.dart'
    show
        OldMove,
        OldObjectsEngine,
        OldObjectsHost,
        debugHostReturn,
        debugAfterOldMoveCommit,
        debugBeforeDrain,
        debugBeforeOldLease,
        debugBeforeOldMoveCommit,
        debugBeforeOldReap,
        debugInPageWait,
        debugOldLeaseHeld;
import 'package:cellar/src/backends/indexed_db/indexed_db_backend_web.dart'
    show
        indexedDbBackendHoldsOlderObjects,
        indexedDbBackendOpening,
        indexedDbBackendSettled;
import 'package:cellar/src/backends/indexed_db/indexed_db_opening.dart'
    show openingTimerKey;
import 'package:cellar/src/backends/indexed_db/store/object_changes.dart'
    show debugAfterDeleteLookup;
import 'package:cellar/src/backends/indexed_db/store/object_transfers.dart'
    show debugBeforeCopyLease;
import 'package:cellar/src/foundation/chunk_buffer/chunk_buffer.dart';
import 'package:cellar/src/foundation/event_loop/event_loop.dart';
import 'package:cellar/src/testing/kit/list_all.dart';
import 'package:test/test.dart';
import 'package:web/web.dart' as web;

import '../../harness/bytes_by.dart';
import '../../harness/fixture_law.dart';
import '../../harness/heard_by_zone.dart';
import '../../harness/no_timers.dart';
import '../../harness/sha256.dart';
import '../../harness/step_log.dart';
import '../../harness/timeouts.dart';
import 'indexed_db_fixture_loader.dart';
import 'indexed_db_helpers.dart';
import 'old_stores.dart';

var _databases = 0;

const Duration _bound = Duration(seconds: 20);

String _name(String label) => 'cellar_rung_${label}_${_databases++}';

final List<(String, StoreFixture)> _fixtures = [
  ('default stack', defaultStackStore),
  ('bare store', bareStore),
];

/// The old records of [store] that hold [object]: its manifest, its chunks in
/// every generation, or the raw record itself when the store has no manifest.
List<String> oldRowKeysOf(StoreFixture store, ObjectFixture object) {
  final key = object.key;
  return [
    for (final record in store.records)
      if (record.key == key ||
          record.key == '${key}__manifest' ||
          (_chunkKey.hasMatch(record.key) &&
              record.key.replaceFirst(_chunkKey, '') == key))
        record.key,
  ];
}

/// [store] with one object of each kind it holds: empty, small, of more than
/// one chunk, under a nested key. A fault test opens a store twice for every
/// write of the move, and each kind has every write there is.
StoreFixture _oneOfEachKind(StoreFixture store) {
  final kinds = <bool Function(ObjectFixture)>[
    (o) => o.size == 0,
    (o) => o.size > 0 && o.size <= 64,
    (o) => o.size > 65536,
    (o) => o.key.contains('/'),
  ];
  final objects = {
    for (final isKind in kinds) store.objects.where(isKind).firstOrNull,
  }.nonNulls.toList()..sort((a, b) => a.key.compareTo(b.key));
  final rows = {for (final object in objects) ...oldRowKeysOf(store, object)};
  return StoreFixture.inline(
    name: '${store.name}, one of each kind',
    version: store.version,
    stores: store.stores,
    records: [
      for (final record in store.records)
        if (rows.contains(record.key)) record,
    ],
    objects: objects,
  );
}

final _chunkKey = RegExp(r'__g\d+__c\d+$');

ExpectedObject _expected(ObjectFixture obj) => ExpectedObject(
  key: obj.key,
  size: obj.size,
  sha256: obj.sha256,
  contentType: obj.contentType,
  metadata: obj.metadata,
  lastModified: obj.lastModified,
  etag: obj.etag,
);

Future<void> _expectObject(IndexedDbBackend backend, ObjectFixture obj) async {
  await expectObjectLine(backend, _expected(obj));
  await _expectReadPaths(backend, obj);
}

Future<void> _expectReadPaths(
  IndexedDbBackend backend,
  ObjectFixture obj,
) async {
  final bytes = await backend.read(obj.key);
  final streamed = <int>[];
  await for (final chunk in backend.readStream(obj.key)) {
    streamed.addAll(chunk);
  }
  expect(streamed.length, obj.size, reason: '${obj.key} stream length');
  expect(sha256Hex(streamed), obj.sha256, reason: '${obj.key} stream bytes');

  if (obj.size > 0) {
    final whole = await backend.readRange(obj.key, start: 0, length: obj.size);
    expect(whole, bytes, reason: '${obj.key} whole range');
    final start = obj.size > 4 ? 1 : 0;
    final length = obj.size - start > 7 ? 7 : obj.size - start;
    expect(
      await backend.readRange(obj.key, start: start, length: length),
      bytes.sublist(start, start + length),
      reason: '${obj.key} short range',
    );
    if (obj.size > 65536 + 20) {
      const from = 65530;
      const count = 20;
      expect(
        await backend.readRange(obj.key, start: from, length: count),
        bytes.sublist(from, from + count),
        reason: '${obj.key} range across the 1.0.0 chunk boundary',
      );
    }
  } else {
    expect(
      await backend.readRange(obj.key, start: 0, length: 1),
      isEmpty,
      reason: '${obj.key} range of an empty object',
    );
  }
}

Future<void> _expectAllObjects(
  IndexedDbBackend backend,
  StoreFixture store,
) async {
  await expectStoreLine(backend, [
    for (final obj in store.objects) _expected(obj),
  ]);
  for (final obj in store.objects) {
    await _expectReadPaths(backend, obj);
  }
}

/// Holds the shared lock of every old object's 1.0.0 generation, so the
/// drain skips them while the test reads the old objects as 1.0.0 left them.
Future<List<Future<void> Function()>> _holdOldLeases(
  String databaseName,
  StoreFixture store,
) async {
  final locks = globalLockManager()!;
  final releases = <Future<void> Function()>[];
  for (final obj in store.objects) {
    final manifestKey = '${obj.key}__manifest';
    final manifest = store.records
        .where((record) => record.key == manifestKey)
        .firstOrNull;
    final generation = manifest == null
        ? 0
        : int.parse(manifest.metadata['generation']!);
    final lease = 'v1:$generation:${obj.key}';
    final release = await holdLock(
      locks,
      generationLockName(databaseName, lease),
      shared: true,
    );
    releases.add(release!);
  }
  return releases;
}

// ── Browser patches, restored after each test ──────────────────────────

final _originals = <(JSObject, String), JSAny?>{};

JSObject _prototype(String className) => globalContext
    .getProperty<JSObject>(className.toJS)
    .getProperty<JSObject>('prototype'.toJS);

void _patch(JSObject prototype, String method, JSAny? replacement) {
  _originals.putIfAbsent((
    prototype,
    method,
  ), () => prototype.getProperty<JSAny?>(method.toJS));
  prototype.setProperty(method.toJS, replacement);
}

void _restorePatches() {
  _originals.forEach((target, original) {
    target.$1.setProperty(target.$2.toJS, original);
  });
  _originals.clear();
}

/// Fails the [nth] write (put or delete on any object store, 1-based) with an
/// `UnknownError`, or only counts the writes when [nth] is 0.
final class _WriteFault {
  _WriteFault(this.nth);

  final int nth;
  final Completer<void> triggered = Completer<void>();
  JSObject? _state;

  int get writes {
    final state = _state;
    if (state == null) return 0;
    return state.getProperty<JSNumber>('count'.toJS).toDartInt;
  }

  void install() {
    final state = JSObject()
      ..setProperty('count'.toJS, 0.toJS)
      ..setProperty('nth'.toJS, nth.toJS)
      ..setProperty(
        'hit'.toJS,
        (() {
          if (!triggered.isCompleted) triggered.complete();
        }).toJS,
      );
    _state = state;
    final factory = globalContext
        .getProperty<JSFunction>('Function'.toJS)
        .callAsConstructor<JSFunction>(
          'original'.toJS,
          'state'.toJS,
          'return function () {'
                  ' state.count++;'
                  ' if (state.nth > 0 && state.count === state.nth) {'
                  '   state.hit();'
                  '   throw new DOMException("simulated failure",'
                  '       "UnknownError");'
                  ' }'
                  ' return original.apply(this, arguments); };'
              .toJS,
        );
    final proto = _prototype('IDBObjectStore');
    for (final method in ['put', 'delete']) {
      final original = proto.getProperty<JSFunction>(method.toJS);
      _patch(
        proto,
        method,
        factory.callAsFunction(null, original, state)! as JSFunction,
      );
    }
  }
}

/// Aborts the transaction of the next [method] call on an object store, after
/// the call: every request the transaction still has pending fails.
void _abortAfter(String method) {
  final proto = _prototype('IDBObjectStore');
  final original = proto.getProperty<JSFunction>(method.toJS);
  final factory = globalContext
      .getProperty<JSFunction>('Function'.toJS)
      .callAsConstructor<JSFunction>(
        'original'.toJS,
        'return function () {'
                ' var request = original.apply(this, arguments);'
                ' this.transaction.abort();'
                ' return request; };'
            .toJS,
      );
  _patch(proto, method, factory.callAsFunction(null, original)! as JSFunction);
}

/// Refuses every write of a record or a part with a `QuotaExceededError`,
/// leaving deletes and the reserved store's commit counter to succeed, as a
/// delete on a full store does.
final class _RefuseWrites {
  JSObject? _state;

  int get refused => _state?.getProperty<JSNumber>('count'.toJS).toDartInt ?? 0;

  void install() {
    final state = JSObject()..setProperty('count'.toJS, 0.toJS);
    _state = state;
    final factory = globalContext
        .getProperty<JSFunction>('Function'.toJS)
        .callAsConstructor<JSFunction>(
          'original'.toJS,
          'state'.toJS,
          'return function () {'
                  ' if (this.name === "parts" ||'
                  '     (this.name === "objects" && arguments[1] !== "")) {'
                  '   state.count++;'
                  '   throw new DOMException("simulated full",'
                  '       "QuotaExceededError");'
                  ' }'
                  ' return original.apply(this, arguments); };'
              .toJS,
        );
    final proto = _prototype('IDBObjectStore');
    final original = proto.getProperty<JSFunction>('put'.toJS);
    _patch(
      proto,
      'put',
      factory.callAsFunction(null, original, state)! as JSFunction,
    );
  }
}

/// Runs the walls of the IndexedDB 1.0.0 data rung.
/// An [OldTx] over one raw IndexedDB transaction, for a test that drives a
/// reader's method directly.
final class _RawOldTx implements OldTx {
  _RawOldTx(this.tx);

  final web.IDBTransaction tx;

  @override
  web.IDBObjectStore store(String name) => tx.objectStore(name);

  @override
  void put(String store, JSAny? value, JSAny key) {
    tx.objectStore(store).put(value, key);
  }

  @override
  void delete(String store, JSAny key) {
    tx.objectStore(store).delete(key);
  }

  @override
  void deletePrefix(String store, String prefix, web.IDBKeyRange range) {
    tx.objectStore(store).delete(range);
  }

  @override
  void clear(String store) {
    tx.objectStore(store).clear();
  }

  @override
  void deleteAt(String store, web.IDBCursorWithValue cursor) {
    cursor.delete();
  }

  @override
  void read(web.IDBRequest request, void Function(JSAny? value) then) {
    request.onsuccess = ((web.Event _) {
      then(request.result);
    }).toJS;
    request.onerror = ((web.Event _) {
      tx.abort();
    }).toJS;
  }

  @override
  void fail(Object error) => tx.abort();
}

/// The length of the browser's buffer that [bytes] keep alive. The browser is
/// asked: compiled to WebAssembly, Dart answers the length of the view.
int _heldBy(Uint8List bytes) => bytes.toJS
    .getProperty<JSArrayBuffer>('buffer'.toJS)
    .getProperty<JSNumber>('byteLength'.toJS)
    .toDartInt;

/// Runs [IndexedDbFrom1Reader.reapIn] for [key] in one read-write transaction
/// on `files`, and returns once the transaction has committed.
Future<void> _reapInRaw(web.IDBDatabase db, String key) {
  final done = Completer<void>();
  final tx = db.transaction('files'.toJS, 'readwrite');
  tx.oncomplete = ((web.Event _) {
    done.complete();
  }).toJS;
  tx.onabort = ((web.Event _) {
    done.completeError(StateError('the reap transaction aborted'));
  }).toJS;
  const IndexedDbFrom1Reader().reapIn(_RawOldTx(tx), key);
  return done.future;
}

/// Test seam: the reads of [key] in `files` numbered [nths] answer nothing, as
/// an absent key answers; every other read is real. Undone by [_restorePatches].
void _answerNothingOnGet(String key, List<int> nths) {
  globalContext.setProperty('__nothingKey'.toJS, key.toJS);
  globalContext.setProperty('__nothingNths'.toJS, nths.jsify());
  globalContext.setProperty('__nothingSeen'.toJS, 0.toJS);
  final factory = globalContext
      .getProperty<JSFunction>('Function'.toJS)
      .callAsConstructor<JSFunction>(
        'original'.toJS,
        r'''return function (key) {
          if (this.name === 'files' && String(key) === window.__nothingKey) {
            window.__nothingSeen = window.__nothingSeen + 1;
            if (window.__nothingNths.indexOf(window.__nothingSeen) >= 0) {
              return original.call(this, '__no_such_key__');
            }
          }
          return original.apply(this, arguments); };'''
            .toJS,
      );
  final store = _prototype('IDBObjectStore');
  _patch(
    store,
    'get',
    factory.callAsFunction(null, store.getProperty<JSFunction>('get'.toJS))!
        as JSFunction,
  );
}

/// Counts every read of `files` that asks for values; the answer lists them so
/// far, as `<method> <key>`. Undone by [_restorePatches].
List<String> Function() _countValueReads() {
  globalContext.setProperty('__valueReads'.toJS, <JSAny>[].toJS);
  final factory = globalContext
      .getProperty<JSFunction>('Function'.toJS)
      .callAsConstructor<JSFunction>(
        'original'.toJS,
        'method'.toJS,
        r'''return function (key) {
          if (this.name === 'files') {
            window.__valueReads.push(method + ' ' + String(key));
          }
          return original.apply(this, arguments); };'''
            .toJS,
      );
  final store = _prototype('IDBObjectStore');
  for (final method in ['get', 'getAll', 'openCursor']) {
    final original = store.getProperty<JSFunction>(method.toJS);
    _patch(
      store,
      method,
      factory.callAsFunction(null, original, method.toJS)! as JSFunction,
    );
  }
  return () => [
    for (final read
        in globalContext
            .getProperty<JSArray<JSString>>('__valueReads'.toJS)
            .toDart)
      read.toDart,
  ];
}

/// Plants the 1.0.0 object [key] of [count] chunks of [chunkSize] bytes, each
/// byte its place in the object modulo 251, in one transaction.
Future<void> _plantManyChunks(
  String name,
  String key,
  int count, {
  int chunkSize = 1,
}) async {
  final db = await _openDb(name);
  final done = Completer<void>();
  final tx = db.transaction('files'.toJS, 'readwrite');
  tx.oncomplete = ((web.Event _) => done.complete()).toJS;
  tx.onabort = ((web.Event _) => done.completeError(StateError('plant'))).toJS;
  final store = tx.objectStore('files');
  final when = DateTime.utc(2024, 5, 6);
  final chunk = Uint8List(chunkSize);
  for (var i = 0; i < count; i++) {
    for (var j = 0; j < chunkSize; j++) {
      chunk[j] = (i * chunkSize + j) % 251;
    }
    store.put(_oldRecord(chunk, const {}, when), '${key}__g0__c$i'.toJS);
  }
  store.put(
    _oldRecord(Uint8List(0), {
      'generation': '0',
      'chunkCount': '$count',
      'totalSize': '${count * chunkSize}',
    }, when),
    '${key}__manifest'.toJS,
  );
  await done.future;
  db.close();
}

/// The reply of one request, as a Dart value.
Future<JSAny?> _replyOf(web.IDBRequest request) {
  final answer = Completer<JSAny?>();
  request.onsuccess = ((web.Event _) {
    answer.complete(request.result);
  }).toJS;
  request.onerror = ((web.Event _) {
    answer.completeError(StateError('request failed'));
  }).toJS;
  return answer.future;
}

void runIndexedDbMigrationsBattery() {
  setUpAll(loadOldStores);
  tearDown(() {
    _restorePatches();
    debugBeforeOldLease = null;
    debugAfterOldMoveCommit = null;
    debugBeforeOldMoveCommit = null;
    debugBeforeDrain = null;
    debugBeforeOldReap = null;
    debugOldLeaseHeld = null;
    debugInPageWait = null;
  });

  group('G3: a 1.0.0 fixture opens and every object reads byte for byte', () {
    for (final (label, store) in _fixtures) {
      test('$label: before any move and after all', () async {
        final name = _name('g3');
        await loadStoreFixture(name, store);
        final releases = await _holdOldLeases(name, store);
        final notices = <String>[];
        final before = IndexedDbBackend(
          databaseName: name,
          onNotice: (notice) => notices.add(notice.message),
        );
        try {
          expect(await before.exists('__probe__'), isFalse);
          expect(indexedDbBackendHoldsOlderObjects(before), isTrue);
          await _expectAllObjects(before, store);

          for (final release in releases) {
            await release();
          }
        } finally {
          await before.dispose();
        }

        final after = IndexedDbBackend(
          databaseName: name,
          onNotice: (notice) => notices.add(notice.message),
        );
        try {
          expect(await after.exists('__probe__'), isFalse);
          await waitForOldStoreDrained(name, after);
          expect(await rawAllKeys(name, 'files'), isEmpty);
          await _expectAllObjects(after, store);
          await after.capabilities.leftovers!.sweep();
          await expectIndexedDbNoResidue(name);
        } finally {
          await after.dispose();
        }

        // The next open finds nothing old and builds no rung.
        final again = IndexedDbBackend(databaseName: name);
        try {
          expect(await again.exists('__probe__'), isFalse);
          expect(indexedDbBackendHoldsOlderObjects(again), isFalse);
          await _expectAllObjects(again, store);
        } finally {
          await again.dispose();
        }
        expect(
          notices.where((m) => m.contains('were moved')).toList(),
          hasLength(1),
          reason: 'the move tells onNotice once',
        );
      }, timeout: t(30));
    }

    test('a notice of the move that throws goes to the zone once, and every '
        'object moves', () async {
      final name = _name('g3_throws');
      await loadStoreFixture(name, defaultStackStore);
      final heard = await heardByZone(() async {
        final backend = IndexedDbBackend(
          databaseName: name,
          onNotice: (notice) => throw StateError(notice.message),
        );
        addTearDown(backend.dispose);
        expect(await backend.exists('__probe__'), isFalse);
        await waitForOldStoreDrained(name, backend);
        await indexedDbBackendSettled(backend);
        await _expectAllObjects(backend, defaultStackStore);
      });
      expect(heard, [
        isA<StateError>().having(
          (error) => error.message,
          'message',
          contains('were moved'),
        ),
      ]);
      expect(await rawAllKeys(name, 'files'), isEmpty);
    }, timeout: t(30));

    test('F5: after the drain, new writes land in the current space and no '
        'old-layout key is written again', () async {
      final name = _name('f5');
      await loadStoreFixture(name, defaultStackStore);
      final backend = IndexedDbBackend(databaseName: name);
      addTearDown(backend.dispose);
      expect(await backend.exists('__probe__'), isFalse);
      await waitForOldStoreDrained(name, backend);

      final bytes = Uint8List.fromList(List.generate(100, (i) => i % 251));
      await backend.write('new', bytes);
      await backend.write(
        'newest',
        bytes.sublist(0, 10),
        const WriteOptions(contentType: 'c/t', metadata: {'m': '1'}),
      );
      await backend.replaceMetadata(
        'newest',
        contentType: 'c/t2',
        metadata: {'m': '2'},
      );
      await backend.capabilities.ageStamps!.stamp(
        'newest',
        agedFrom: DateTime.utc(2025),
        ifMatch: (await backend.head('newest'))!.etag!,
      );
      await backend.copy('new', 'copied');
      await backend.capabilities.mover!.move('copied', 'moved');
      await backend.delete('new');

      expect(await rawAllKeys(name, 'files'), isEmpty);
      final objectKeys = await rawObjectKeys(name);
      expect(
        objectKeys
            .where((k) => k.contains('__manifest') || k.contains('__g'))
            .toList(),
        isEmpty,
        reason: 'no objects row carries an old-layout key',
      );
      for (final key in await rawAllKeys(name, 'parts')) {
        final cells = key!.dartify()! as List;
        final oldKey = cells[0]! as String;
        expect(
          oldKey.contains('__manifest') || oldKey.contains('__g'),
          isFalse,
          reason: 'no part names an old-layout key: $oldKey',
        );
      }
      expect(await backend.read('newest'), bytes.sublist(0, 10));
      expect(await backend.read('moved'), bytes);
    }, timeout: t(30));
  });

  group('G4: the ladder is whole', () {
    test('the rungs cover version 1 to the current one, and opening the '
        'fixture runs them in order', () async {
      expect(indexedDbSchemaRungVersions.first, 1);
      expect(indexedDbSchemaRungVersions.last, indexedDbSchemaVersion);
      for (var i = 1; i < indexedDbSchemaRungVersions.length; i++) {
        expect(
          indexedDbSchemaRungVersions[i],
          indexedDbSchemaRungVersions[i - 1] + 1,
          reason: 'no gap in the ladder',
        );
      }

      indexedDbSchemaRungLog.clear();
      final freshName = _name('ladder_fresh');
      final fresh = IndexedDbBackend(databaseName: freshName);
      try {
        await fresh.exists('__probe__');
        expect(indexedDbSchemaRungLog, [
          for (final version in indexedDbSchemaRungVersions) 'to:$version',
        ]);
      } finally {
        await fresh.dispose();
      }

      final oldName = _name('ladder_old');
      await loadStoreFixture(oldName, defaultStackStore);
      indexedDbSchemaRungLog.clear();
      final old = IndexedDbBackend(databaseName: oldName);
      try {
        await old.exists('__probe__');
        expect(indexedDbSchemaRungLog, [
          for (final version in indexedDbSchemaRungVersions)
            if (version > 1) 'to:$version',
        ]);
        await waitForOldStoreDrained(oldName, old);
      } finally {
        await old.dispose();
      }
    }, timeout: t(30));

    test('the ladder skips the format-1 probe on a store born at 2', () async {
      final freshName = _name('born_probe_fresh');
      final fresh = IndexedDbBackend(databaseName: freshName);
      indexedDbLadderProbes.clear();
      try {
        await fresh.exists('__probe__');
      } finally {
        await fresh.dispose();
      }
      expect(indexedDbLadderProbes, isEmpty);

      final oldName = _name('born_probe_old');
      await loadStoreFixture(oldName, defaultStackStore);
      indexedDbLadderProbes.clear();
      final old = IndexedDbBackend(databaseName: oldName);
      try {
        await old.exists('__probe__');
      } finally {
        await old.dispose();
      }
      expect(indexedDbLadderProbes, [1]);
    }, timeout: t(30));
  });

  group('G7: a new store runs no rung', () {
    test('a store the current code made opens with an empty rung log and '
        'no older objects', () async {
      final name = _name('g7');
      final made = IndexedDbBackend(databaseName: name);
      try {
        await made.write('k', Uint8List.fromList([1, 2, 3]));
      } finally {
        await made.dispose();
      }
      indexedDbSchemaRungLog.clear();
      final reopened = IndexedDbBackend(databaseName: name);
      try {
        expect(await reopened.exists('k'), isTrue);
        expect(indexedDbSchemaRungLog, isEmpty);
        expect(indexedDbBackendHoldsOlderObjects(reopened), isFalse);
        expect(await rawAllKeys(name, 'files'), isEmpty);
        expect(await reopened.read('k'), Uint8List.fromList([1, 2, 3]));
      } finally {
        await reopened.dispose();
      }
    }, timeout: t(20));
  });

  group('G5: a fault at every write leaves every object whole', () {
    for (final (label, whole) in _fixtures) {
      test('$label: a fault at each write of a move, then reopen', () async {
        final store = _oneOfEachKind(whole);
        final cleanName = _name('fault_clean');
        await loadStoreFixture(cleanName, store);
        final counter = _WriteFault(0)..install();
        final clean = IndexedDbBackend(databaseName: cleanName);
        await clean.exists('__probe__');
        await waitForOldStoreDrained(cleanName, clean);
        final total = counter.writes;
        _restorePatches();
        await clean.dispose();
        // A move writes at least each object's row and removes its old rows.
        expect(total, greaterThanOrEqualTo(2 * store.objects.length));
        printOnFailure('$total writes move ${store.objects.length} objects');

        for (var nth = 1; nth <= total; nth++) {
          final name = _name('fault');
          await loadStoreFixture(
            name,
            store,
          ).boundedStep(_bound, 'the store of fault $nth is laid down');
          final fault = _WriteFault(nth)..install();
          final first = IndexedDbBackend(databaseName: name);
          try {
            await first
                .exists('__probe__')
                .boundedStep(_bound, 'fault $nth: the first open answers');
            await fault.triggered.future.boundedStep(
              _bound,
              'fault $nth fires',
            );
          } finally {
            await first.dispose().boundedStep(
              _bound,
              'fault $nth: the first backend is disposed',
            );
            _restorePatches();
          }

          final reopened = IndexedDbBackend(databaseName: name);
          try {
            expect(
              await reopened
                  .exists('__probe__')
                  .boundedStep(_bound, 'fault $nth: the second open answers'),
              isFalse,
            );
            await waitForOldStoreDrained(
              name,
              reopened,
            ).boundedStep(_bound, 'fault $nth: the drain ends');
            await reopened.capabilities.leftovers!.sweep().boundedStep(
              _bound,
              'fault $nth: the sweep ends',
            );
            await _expectAllObjects(
              reopened,
              store,
            ).boundedStep(_bound, 'fault $nth: every object is read');
            await expectIndexedDbNoResidue(name)
                .boundedStep(_bound, 'fault $nth: the residue is looked for');
          } finally {
            await reopened.dispose();
          }
        }

        // One fault index past the last write never fires: the drain then
        // finishes untouched, which proves the count above was every write.
        final pastName = _name('fault_past');
        await loadStoreFixture(pastName, store);
        final past = _WriteFault(total + 1)..install();
        final pastBackend = IndexedDbBackend(databaseName: pastName);
        try {
          expect(await pastBackend.exists('__probe__'), isFalse);
          await waitForOldStoreDrained(pastName, pastBackend);
          expect(past.triggered.isCompleted, isFalse);
          expect(past.writes, total);
        } finally {
          await pastBackend.dispose();
          _restorePatches();
        }
      }, timeout: t(60));
    }

    test('two instances drain one store: every object reads whole and the '
        'store ends clean', () async {
      final name = _name('two_instances');
      await loadStoreFixture(name, defaultStackStore);
      final a = IndexedDbBackend(databaseName: name);
      final b = IndexedDbBackend(databaseName: name);
      try {
        await Future.wait([a.exists('__probe__'), b.exists('__probe__')])
            .boundedStep(_bound, 'both instances open');
        await waitForOldStoreDrained(name, a, b);
        await _expectAllObjects(a, defaultStackStore);
        await _expectAllObjects(b, defaultStackStore);
        await a.capabilities.leftovers!.sweep();
        await b.capabilities.leftovers!.sweep();
        await expectIndexedDbNoResidue(name);
      } finally {
        await a.dispose();
        await b.dispose();
      }
    }, timeout: t(60));

    for (final (label, store) in _fixtures) {
      test('$label on a full store: read, list and delete pass, and no write '
          'changes files', () async {
        final name = _name('full');
        await loadStoreFixture(name, store);
        final refuse = _RefuseWrites()..install();
        final backend = IndexedDbBackend(databaseName: name);
        try {
          expect(await backend.exists('__probe__'), isFalse);
          await indexedDbBackendSettled(backend);
          expect(refuse.refused, greaterThan(0));
          final before = await rawAllKeys(name, 'files');
          expect(
            before,
            hasLength(store.records.length),
            reason: 'the drain changed nothing in files',
          );

          await _expectAllObjects(backend, store);

          final gone = store.aSmallOne;
          await backend.delete(gone.key);
          expect(await backend.head(gone.key), isNull);
          expect(await backend.exists(gone.key), isFalse);
          final after = await rawAllKeys(name, 'files');
          final goneKeys = oldRowKeysOf(store, gone);
          expect(
            after,
            hasLength(before.length - goneKeys.length),
            reason: 'only the old rows of the deleted key left files',
          );
          final afterKeys = [
            for (final key in after) (key! as JSString).toDart,
          ];
          for (final gone in goneKeys) {
            expect(afterKeys, isNot(contains(gone)));
          }

          final remaining = [
            for (final obj in store.objects)
              if (obj.key != gone.key) obj,
          ];
          final listed = [for (final entry in await backend.list('')) entry.key]
            ..sort();
          expect(listed, [for (final obj in remaining) obj.key]..sort());
          for (final obj in remaining) {
            await _expectObject(backend, obj);
          }
          await expectLater(
            backend.read(gone.key),
            throwsA(isA<ObjectNotFoundError>()),
          );
        } finally {
          await backend.dispose();
          _restorePatches();
        }

        // With room again, the next open finishes the move.
        final reopened = IndexedDbBackend(databaseName: name);
        try {
          expect(await reopened.exists('__probe__'), isFalse);
          await waitForOldStoreDrained(name, reopened);
          await reopened.capabilities.leftovers!.sweep();
          final gone = store.aSmallOne;
          final remaining = [
            for (final obj in store.objects)
              if (obj.key != gone.key) obj,
          ];
          final listed = [
            for (final entry in await reopened.list('')) entry.key,
          ]..sort();
          expect(listed, [for (final obj in remaining) obj.key]..sort());
          for (final obj in remaining) {
            await _expectObject(reopened, obj);
          }
          await expectIndexedDbNoResidue(name);
        } finally {
          await reopened.dispose();
        }
      }, timeout: t(60));
    }
  });

  group('unknown record shapes', () {
    test('are noticed once, never listed and never deleted', () async {
      final name = _name('unknown');
      await makeOldStore(name);
      await rawPut(
        name,
        'files',
        'mystery'.toJS,
        JSObject()..setProperty('strange'.toJS, 1.toJS),
      );
      final notices = <String>[];
      final backend = IndexedDbBackend(
        databaseName: name,
        onNotice: (notice) => notices.add(notice.message),
      );
      try {
        expect(await backend.exists('mystery'), isFalse);
        await indexedDbBackendSettled(backend);
        final unknownNotices = notices
            .where((m) => m.contains('cannot read'))
            .toList();
        expect(unknownNotices, hasLength(1), reason: 'one notice');
        expect(unknownNotices.single, contains('mystery'));
        expect(await backend.list(''), isEmpty);
        await expectLater(
          backend.read('mystery'),
          throwsA(isA<ObjectNotFoundError>()),
        );
        expect(
          await rawGet(name, 'files', 'mystery'.toJS),
          isNotNull,
          reason: 'kept as it is',
        );
      } finally {
        await backend.dispose();
      }

      // A second open leaves it there too.
      final again = IndexedDbBackend(databaseName: name);
      try {
        expect(await again.exists('mystery'), isFalse);
        await indexedDbBackendSettled(again);
        expect(await rawGet(name, 'files', 'mystery'.toJS), isNotNull);
      } finally {
        await again.dispose();
      }
    }, timeout: t(20));
  });

  group('G9: the drain makes no timer', () {
    for (final (label, store) in _fixtures) {
      test('the drain of the $label fixture makes no timer', () async {
        final name = _name('g9');
        await loadStoreFixture(name, store);
        // The open's own watch is the one timer the drain may make; any other
        // timer, in the drain or beside it, still fails.
        await withoutTimers(() async {
          final backend = IndexedDbBackend(databaseName: name);
          await backend.exists('__probe__');
          await indexedDbBackendSettled(backend);
          await backend.dispose();
        }, allowed: openingTimerKey);
        expect(await rawAllKeys(name, 'files'), isEmpty);
      }, timeout: t(30));
    }
  });

  group('F12: a chunk row with no manifest', () {
    test('survives the drain and every open, and goes when its key is '
        'written or deleted', () async {
      final name = _name('orphan');
      await makeOldStore(name);
      await plantPlainOldRecord(
        name,
        'w__g0__c0',
        Uint8List.fromList([1, 2, 3]),
      );
      await plantPlainOldRecord(name, 'd__g0__c0', Uint8List.fromList([4, 5]));
      await plantPlainOldRecord(name, 'keep__g0__c0', Uint8List.fromList([6]));

      final first = IndexedDbBackend(databaseName: name);
      try {
        await first.exists('__probe__');
        await indexedDbBackendSettled(first);
        expect(await rawGet(name, 'files', 'w__g0__c0'.toJS), isNotNull);
        expect(await rawGet(name, 'files', 'd__g0__c0'.toJS), isNotNull);
        expect(await rawGet(name, 'files', 'keep__g0__c0'.toJS), isNotNull);
      } finally {
        await first.dispose();
      }

      final second = IndexedDbBackend(databaseName: name);
      try {
        await second.exists('__probe__');
        await indexedDbBackendSettled(second);
        expect(await rawGet(name, 'files', 'w__g0__c0'.toJS), isNotNull);
        expect(await rawGet(name, 'files', 'd__g0__c0'.toJS), isNotNull);
        expect(await rawGet(name, 'files', 'keep__g0__c0'.toJS), isNotNull);

        await second.write('w', Uint8List.fromList([9, 9]));
        expect(await rawGet(name, 'files', 'w__g0__c0'.toJS), isNull);
        expect(await rawGet(name, 'files', 'd__g0__c0'.toJS), isNotNull);

        await second.delete('d');
        expect(await rawGet(name, 'files', 'd__g0__c0'.toJS), isNull);
        expect(await rawGet(name, 'files', 'keep__g0__c0'.toJS), isNotNull);
      } finally {
        await second.dispose();
      }

      final third = IndexedDbBackend(databaseName: name);
      try {
        await third.exists('__probe__');
        await indexedDbBackendSettled(third);
        expect(await rawGet(name, 'files', 'keep__g0__c0'.toJS), isNotNull);
      } finally {
        await third.dispose();
      }
    }, timeout: t(30));
  });

  group('a live chunk key is no object of its own', () {
    test('exists is false, a write or delete of a live chunk key leaves the '
        'chunks whole, and the object reads byte for byte', () async {
      final name = _name('p47_bare_chunk');
      await makeOldStore(name);
      final bytes = Uint8List.fromList(List.generate(200, (i) => i % 251));
      await plantOldChunkedObject(name, 'k', bytes, chunkSize: 100);
      final hold = await _holdLeases(name, ['k']);
      final backend = IndexedDbBackend(databaseName: name);
      try {
        expect(await backend.exists('__probe__'), isFalse);
        expect(await backend.exists('k__g0__c0'), isFalse);
        await backend.write('k__g0__c0', Uint8List.fromList([9]));
        await backend.delete('k__g1__c0');
        await backend.delete('k__g0__c1');
        for (final release in hold) {
          await release();
        }
        expect(await backend.read('k'), orderedEquals(bytes));
      } finally {
        await backend.dispose();
      }
    }, timeout: t(30));
  });

  group('1.0.0 never wrote cellar.crc32, so the name is the caller\'s', () {
    test('a manifest with a caller\'s cellar.crc32 reads its bytes, and the '
        'drain carries the name into the 2.0 record', () async {
      final name = _name('p48_crc');
      await makeOldStore(name);
      final bytes = _bytesOf('bytes under a caller checksum name');
      await plantOldChunkedObject(
        name,
        'k',
        bytes,
        metadata: {'cellar.crc32': 'deadbeef'},
      );
      // The drain passes by an object that a reader holds, so it starts only
      // when the read of the old object is over.
      final readOver = Completer<void>();
      debugBeforeDrain = () => readOver.future;
      final backend = IndexedDbBackend(databaseName: name);
      try {
        expect(await backend.exists('__probe__'), isFalse);
        expect(await backend.read('k'), bytes);
        readOver.complete();
        await waitForOldStoreDrained(name, backend);
      } finally {
        if (!readOver.isCompleted) readOver.complete();
        await backend.dispose();
      }
      final record = await rawObjectRecord(name, 'k');
      expect((record!['metadata']! as Map)['cellar.crc32'], 'deadbeef');
    }, timeout: t(30));
  });

  group('a reap of a live object whose manifest answers nothing once', () {
    final bytes = bytesBy(3 * 64 * 1024, (i) => i % 251);

    test('reapIn keeps the chunks of the live object (the manifest answers '
        'nothing once)', () async {
      final name = _name('reap_nothing');
      await makeOldStore(name);
      await plantOldChunkedObject(name, 'big', bytes);
      final db = await _openDb(name);
      try {
        _answerNothingOnGet('big__manifest', [1]);
        await _reapInRaw(db, 'big');
      } finally {
        _restorePatches();
        db.close();
      }
      expect(
        await rawAllKeys(name, 'files'),
        hasLength(4),
        reason: 'the reap deleted the live chunks',
      );
    }, timeout: t(30));

    test(
      'reapIn keeps the chunks of a live object (control, no fault)',
      () async {
        final name = _name('reap_control');
        await makeOldStore(name);
        await plantOldChunkedObject(name, 'big', bytes);
        final db = await _openDb(name);
        try {
          await _reapInRaw(db, 'big');
        } finally {
          db.close();
        }
        expect(await rawAllKeys(name, 'files'), hasLength(4));
      },
      timeout: t(30),
    );
  });

  group('a get that answers nothing for a row that is there', () {
    final bytes = bytesBy(3 * 64 * 1024, (i) => i % 251);

    test(
      'readStream delivers every byte when chunk 1 answers nothing once',
      () async {
        final name = _name('p20_stream_once');
        await makeOldStore(name);
        await plantOldChunkedObject(name, 'big', bytes);
        final hold = await _holdLeases(name, ['big']);
        final backend = IndexedDbBackend(databaseName: name);
        try {
          expect(await backend.exists('__probe__'), isFalse);
          _answerNothingOnGet('big__g0__c1', [1]);
          final out = <int>[];
          await for (final piece in backend.readStream('big')) {
            out.addAll(piece);
          }
          expect(sha256Hex(Uint8List.fromList(out)), sha256Hex(bytes));
        } finally {
          _restorePatches();
          for (final release in hold) {
            await release();
          }
          await backend.dispose();
        }
      },
      timeout: t(30),
    );

    test(
      'readStream fails with ReadError when chunk 1 answers nothing twice, and '
      'a later read is whole',
      () async {
        final name = _name('p20_stream_twice');
        await makeOldStore(name);
        await plantOldChunkedObject(name, 'big', bytes);
        final hold = await _holdLeases(name, ['big']);
        final backend = IndexedDbBackend(databaseName: name);
        try {
          expect(await backend.exists('__probe__'), isFalse);
          _answerNothingOnGet('big__g0__c1', [1, 2]);
          await expectLater(() async {
            await for (final _ in backend.readStream('big')) {}
          }(), throwsA(isA<ReadError>()));
          _restorePatches();
          expect(await rawAllKeys(name, 'files'), hasLength(4));
          expect(sha256Hex(await backend.read('big')), sha256Hex(bytes));
        } finally {
          _restorePatches();
          for (final release in hold) {
            await release();
          }
          await backend.dispose();
        }
      },
      timeout: t(30),
    );

    test('a chunk row truly deleted is still CorruptedObjectError (Missing chunk 1)', () async {
      final name = _name('p20_missing');
      await makeOldStore(name);
      await plantOldChunkedObject(name, 'big', bytes);
      await rawDelete(name, 'files', 'big__g0__c1'.toJS);
      final hold = await _holdLeases(name, ['big']);
      final backend = IndexedDbBackend(databaseName: name);
      try {
        expect(await backend.exists('__probe__'), isFalse);
        await expectLater(
          () async {
            await for (final _ in backend.readStream('big')) {}
          }(),
          throwsA(
            isA<CorruptedObjectError>().having(
              (error) => error.cause,
              'cause',
              contains('Missing chunk 1'),
            ),
          ),
        );
      } finally {
        for (final release in hold) {
          await release();
        }
        await backend.dispose();
      }
    }, timeout: t(30));

    test('exists and head of a live object are true when its manifest answers '
        'nothing once', () async {
      final name = _name('p20_exists');
      await makeOldStore(name);
      await plantOldChunkedObject(name, 'big', bytes);
      final hold = await _holdLeases(name, ['big']);
      final backend = IndexedDbBackend(databaseName: name);
      try {
        expect(await backend.exists('__probe__'), isFalse);
        _answerNothingOnGet('big__manifest', [1]);
        expect(await backend.exists('big'), isTrue, reason: 'exists');
        _restorePatches();
        _answerNothingOnGet('big__manifest', [1]);
        expect(await backend.head('big'), isNotNull, reason: 'head');
      } finally {
        _restorePatches();
        for (final release in hold) {
          await release();
        }
        await backend.dispose();
      }
    }, timeout: t(30));

    test(
      'a write and a delete of the chunk key big__g0__c0 leave big whole when '
      'its manifest answers nothing once',
      () async {
        for (final op in ['write', 'delete']) {
          final name = _name('p20_chunkkey_$op');
          await makeOldStore(name);
          await plantOldChunkedObject(name, 'big', bytes);
          final hold = await _holdLeases(name, ['big']);
          final backend = IndexedDbBackend(databaseName: name);
          try {
            expect(await backend.exists('__probe__'), isFalse);
            _answerNothingOnGet('big__manifest', [1]);
            if (op == 'write') {
              await backend.write('big__g0__c0', Uint8List.fromList([9]));
            } else {
              await backend.delete('big__g0__c0');
            }
            _restorePatches();
            expect(
              sha256Hex(await backend.read('big')),
              sha256Hex(bytes),
              reason: op,
            );
          } finally {
            _restorePatches();
            for (final release in hold) {
              await release();
            }
            await backend.dispose();
          }
        }
      },
      timeout: t(60),
    );

    test(
      'the drain leaves an object whole and old when a chunk answers nothing '
      'twice, and the next open moves it',
      () async {
        final name = _name('p20_drain_twice');
        await makeOldStore(name);
        await plantOldChunkedObject(name, 'big', bytes);
        _answerNothingOnGet('big__g0__c1', [1, 2]);
        final first = IndexedDbBackend(databaseName: name);
        try {
          expect(await first.exists('__probe__'), isFalse);
          await indexedDbBackendSettled(first);
          expect(await rawAllKeys(name, 'files'), hasLength(4));
          expect(await rawObjectKeys(name), isEmpty);
        } finally {
          _restorePatches();
          await first.dispose();
        }
        final second = IndexedDbBackend(databaseName: name);
        try {
          expect(await second.exists('__probe__'), isFalse);
          await waitForOldStoreDrained(name, second);
          expect(sha256Hex(await second.read('big')), sha256Hex(bytes));
        } finally {
          await second.dispose();
        }
      },
      timeout: t(60),
    );
  });

  group('an old object is read and copied one part at a time', () {
    test('no Uint8List the host returns is larger than one part, during a '
        'stream, a copy or the drain', () async {
      final name = _name('p27_parts');
      await makeOldStore(name);
      // Three parts of bodyPartSize: a whole-object return is larger than one
      // part, and so is a return of two parts. The size is the smallest that
      // shows both; a larger object shows nothing more.
      final bytes = Uint8List(3 * bodyPartSize);
      for (var i = 0; i < bytes.length; i++) {
        bytes[i] = i % 251;
      }
      await plantOldChunkedObject(name, 'big', bytes);
      final hold = await _holdLeases(name, ['big']);
      final backend = IndexedDbBackend(databaseName: name);
      var largest = 0;
      debugHostReturn = (length) {
        if (length > largest) largest = length;
      };
      try {
        expect(await backend.exists('__probe__'), isFalse);

        largest = 0;
        var streamed = 0;
        await for (final piece in backend.readStream('big')) {
          streamed += piece.length;
        }
        expect(streamed, bytes.length);
        expect(largest, lessThanOrEqualTo(bodyPartSize), reason: 'readStream');

        largest = 0;
        await backend.copy('big', 'big2');
        expect(largest, lessThanOrEqualTo(bodyPartSize), reason: 'copy');

        for (final release in hold) {
          await release();
        }
      } finally {
        debugHostReturn = null;
        await backend.dispose();
      }
      // The drain runs at an open, and the first open held the lease: the next
      // open moves the object.
      final second = IndexedDbBackend(databaseName: name);
      try {
        expect(await second.exists('__probe__'), isFalse);
        largest = 0;
        debugHostReturn = (length) {
          if (length > largest) largest = length;
        };
        await waitForOldStoreDrained(name, second);
        expect(largest, lessThanOrEqualTo(bodyPartSize), reason: 'the drain');
        expect(sha256Hex(await second.read('big2')), sha256Hex(bytes));
      } finally {
        debugHostReturn = null;
        await second.dispose();
      }
    }, timeout: t(60));
  });

  group('one version of an old object under a read', () {
    final versionA = Uint8List(3 * bodyPartSize);
    final versionB = Uint8List(3 * bodyPartSize);
    for (var i = 0; i < versionA.length; i++) {
      versionA[i] = i % 251;
      versionB[i] = (i * 7 + 3) % 253;
    }

    Future<void> replaceRaw(String name) async {
      for (final key in await rawStringKeys(name, 'files')) {
        if (key.startsWith('big')) {
          await rawDelete(name, 'files', key.toJS);
        }
      }
      await plantOldChunkedObject(name, 'big', versionB, generation: 1);
    }

    test('a1 a raw replacement between two parts ends the stream with '
        'ObjectNotFoundError (the identity check; no mixed bytes)', () async {
      final name = _name('p27_gap_raw');
      await makeOldStore(name);
      await plantOldChunkedObject(name, 'big', versionA);
      final hold = await _holdLeases(name, ['big']);
      final backend = IndexedDbBackend(databaseName: name);
      final out = BytesBuilder(copy: false);
      Object? error;
      try {
        expect(await backend.exists('__probe__'), isFalse);
        await indexedDbBackendSettled(backend);
        for (final release in hold) {
          await release();
        }
        var replaced = false;
        try {
          await for (final piece in backend.readStream('big')) {
            out.add(piece);
            if (!replaced) {
              replaced = true;
              await replaceRaw(name);
            }
          }
        } catch (caught) {
          error = caught;
        }
      } finally {
        await backend.dispose();
      }
      expect(
        error,
        isA<ObjectNotFoundError>(),
        reason: 'got ${out.length} bytes',
      );
    }, timeout: t(60));

    test(
      'a2 the drain between two parts passes the key by: the stream delivers '
      'the whole object',
      () async {
        final name = _name('p27_gap_drain');
        await makeOldStore(name);
        await plantOldChunkedObject(name, 'big', versionA);
        final hold = await _holdLeases(name, ['big']);
        final backend = IndexedDbBackend(databaseName: name);
        final out = BytesBuilder(copy: false);
        try {
          expect(await backend.exists('__probe__'), isFalse);
          await indexedDbBackendSettled(backend);
          for (final release in hold) {
            await release();
          }
          var drained = false;
          await for (final piece in backend.readStream('big')) {
            out.add(piece);
            if (!drained) {
              drained = true;
              final second = IndexedDbBackend(databaseName: name);
              try {
                expect(await second.exists('__probe__'), isFalse);
                await indexedDbBackendSettled(second);
              } finally {
                await second.dispose();
              }
            }
          }
        } finally {
          await backend.dispose();
        }
        expect(sha256Hex(out.takeBytes()), sha256Hex(versionA));
      },
      timeout: t(60),
    );

    test(
      'a3 a 2.0 write between two parts lands at once, the stream delivers '
      'the whole old object, and a read after it gives the new one',
      () async {
        final name = _name('p27_gap_write');
        await makeOldStore(name);
        await plantOldChunkedObject(name, 'big', versionA);
        final hold = await _holdLeases(name, ['big']);
        final backend = IndexedDbBackend(databaseName: name);
        final out = BytesBuilder(copy: false);
        try {
          expect(await backend.exists('__probe__'), isFalse);
          await indexedDbBackendSettled(backend);
          for (final release in hold) {
            await release();
          }
          var written = false;
          await for (final piece in backend.readStream('big')) {
            out.add(piece);
            if (!written) {
              written = true;
              // Another instance writes while the stream is paused here, so a
              // write that waited for the stream would never end.
              final second = IndexedDbBackend(databaseName: name);
              try {
                await second
                    .write('big', versionB)
                    .boundedStep(_bound, 'write');
              } finally {
                await second.dispose();
              }
            }
          }
          expect(sha256Hex(await backend.read('big')), sha256Hex(versionB));
        } finally {
          await backend.dispose();
        }
        expect(sha256Hex(out.takeBytes()), sha256Hex(versionA));
        final after = IndexedDbBackend(databaseName: name);
        try {
          expect(sha256Hex(await after.read('big')), sha256Hex(versionB));
        } finally {
          await after.dispose();
        }
      },
      timeout: t(60),
    );

    test(
      'c a consumer that writes its own key inside its loop: the write lands, '
      'and the stream still delivers the whole old object',
      () async {
        final name = _name('p27_gap_self');
        await makeOldStore(name);
        await plantOldChunkedObject(name, 'big', versionA);
        final hold = await _holdLeases(name, ['big']);
        final backend = IndexedDbBackend(databaseName: name);
        final out = BytesBuilder(copy: false);
        try {
          expect(await backend.exists('__probe__'), isFalse);
          await indexedDbBackendSettled(backend);
          for (final release in hold) {
            await release();
          }
          var tried = false;
          await for (final piece in backend.readStream('big')) {
            out.add(piece);
            if (!tried) {
              tried = true;
              await backend.write('big', versionB).boundedStep(_bound, 'write');
            }
          }
          expect(sha256Hex(await backend.read('big')), sha256Hex(versionB));
          expect(await rawStringKeys(name, 'files'), isEmpty);
        } finally {
          await backend.dispose();
        }
        expect(sha256Hex(out.takeBytes()), sha256Hex(versionA));
      },
      timeout: t(60),
    );

    test('d a stream cancelled after part 1 frees the lease: a second instance '
        'moves the object', () async {
      final name = _name('p27_gap_cancel');
      await makeOldStore(name);
      await plantOldChunkedObject(name, 'big', versionA);
      final hold = await _holdLeases(name, ['big']);
      final backend = IndexedDbBackend(databaseName: name);
      try {
        expect(await backend.exists('__probe__'), isFalse);
        await indexedDbBackendSettled(backend);
        for (final release in hold) {
          await release();
        }
        await for (final _ in backend.readStream('big')) {
          break;
        }
      } finally {
        await backend.dispose();
      }
      final second = IndexedDbBackend(databaseName: name);
      try {
        expect(await second.exists('__probe__'), isFalse);
        await waitForOldStoreDrained(name, second);
        expect(sha256Hex(await second.read('big')), sha256Hex(versionA));
      } finally {
        await second.dispose();
      }
    }, timeout: t(60));
  });

  group('a value is a copy, and the 512-chunk object is read whole', () {
    test(
      'e the reader gives bytes that do not share the browser buffer',
      () async {
        final name = _name('p27_bodyof');
        await makeOldStore(name);
        // Views, so the browser's buffer of each chunk is longer than the chunk. The
        // browser makes the list: one of Dart's is copied on its way there when the
        // test is compiled to WebAssembly.
        final bytes = newChunkBuffer(2500);
        for (var i = 0; i < bytes.length; i++) {
          bytes[i] = i % 251;
        }
        await plantOldChunkedObject(
          name,
          'big',
          bytes,
          chunkSize: 1000,
          asViews: true,
        );
        await plantPlainOldRecord(name, 'plain', bytes);
        final db = await _openDb(name);
        try {
          const reader = IndexedDbFrom1Reader();
          final raw = await _replyOf(
            db
                .transaction('files'.toJS, 'readonly')
                .objectStore('files')
                .get('big__g0__c0'.toJS),
          );
          expect(
            _heldBy(bodyOf('big', raw!)),
            greaterThan(1000),
            reason: 'the record holds a view of the whole list',
          );
          for (final key in ['big', 'plain']) {
            final found = Completer<OldObject?>();
            reader.findIn(
              _RawOldTx(db.transaction('files'.toJS, 'readonly')),
              key,
              found.complete,
            );
            final object = (await found.future)!;
            for (final (start, end) in [(0, null), (990, 2010)]) {
              final out = BytesBuilder();
              await for (final piece in reader.body(
                db,
                object,
                start: start,
                end: end,
              )) {
                expect(
                  _heldBy(piece),
                  piece.length,
                  reason: '$key from $start',
                );
                out.add(piece);
              }
              expect(out.takeBytes(), bytes.sublist(start, end));
            }
          }
        } finally {
          db.close();
        }
      },
      timeout: t(30),
    );

    test(
      'chunks stored as views of one buffer, as 1.0.0 wrote a whole list, '
      'read whole and by range, and the drain moves their own bytes',
      () async {
        final name = _name('chunk_views');
        await makeOldStore(name);
        final bytes = Uint8List.fromList(List.generate(2500, (i) => i % 251));
        await plantOldChunkedObject(
          name,
          'k',
          bytes,
          chunkSize: 1000,
          asViews: true,
        );
        final readOver = Completer<void>();
        debugBeforeDrain = () => readOver.future;
        final backend = IndexedDbBackend(databaseName: name);
        try {
          expect(await backend.read('k'), orderedEquals(bytes));
          expect(
            await backend.readRange('k', start: 990, length: 1020),
            orderedEquals(bytes.sublist(990, 2010)),
          );
          readOver.complete();
          await waitForOldStoreDrained(name, backend);
          expect(await backend.read('k'), orderedEquals(bytes));
        } finally {
          if (!readOver.isCompleted) readOver.complete();
          await backend.dispose();
        }
      },
      timeout: t(30),
    );

    test(
      'f the 512-chunk object reads whole by readStream while the drain runs',
      () async {
        final name = _name('p27_512_drain');
        await makeOldStore(name);
        final bytes = Uint8List(512 * 64 * 1024);
        for (var i = 0; i < bytes.length; i++) {
          bytes[i] = i % 251;
        }
        await plantOldChunkedObject(name, 'big', bytes);
        final backend = IndexedDbBackend(databaseName: name);
        try {
          expect(await backend.exists('__probe__'), isFalse);
          final drain = IndexedDbBackend(databaseName: name);
          final drained = () async {
            expect(await drain.exists('__probe__'), isFalse);
            await indexedDbBackendSettled(drain);
            await drain.dispose();
          }();
          final out = BytesBuilder(copy: false);
          await for (final piece in backend.readStream('big')) {
            out.add(piece);
          }
          await drained;
          expect(sha256Hex(out.takeBytes()), sha256Hex(bytes));
        } finally {
          await backend.dispose();
        }
      },
      timeout: t(60),
    );
  });

  group(
    'a chunk-shaped plain row, with and without a manifest of its owner',
    () {
      final chunked = bytesBy(2 * 64 * 1024, (i) => i % 251);
      final plain = Uint8List.fromList([7, 7, 7, 7]);

      test('8 with no manifest, the plain row at report__g1__c2 survives the drain and '
          'every open, and a 2.0 write of report removes it', () async {
        final name = _name('p22_no_manifest_write');
        await makeOldStore(name);
        await plantPlainOldRecord(name, 'report__g1__c2', plain);
        for (var open = 0; open < 3; open++) {
          final backend = IndexedDbBackend(databaseName: name);
          try {
            expect(await backend.exists('__probe__'), isFalse);
            await indexedDbBackendSettled(backend);
            expect(
              await backend.read('report__g1__c2'),
              plain,
              reason: 'open $open',
            );
          } finally {
            await backend.dispose();
          }
        }
        expect(await rawStringKeys(name, 'files'), ['report__g1__c2']);
        final backend = IndexedDbBackend(databaseName: name);
        try {
          await backend.write('report', Uint8List.fromList([9]));
          expect(await rawStringKeys(name, 'files'), isEmpty);
        } finally {
          await backend.dispose();
        }
      }, timeout: t(60));

      test(
        '8b with no manifest, a 2.0 delete of report removes the plain row at '
        'report__g1__c2',
        () async {
          final name = _name('p22_no_manifest_delete');
          await makeOldStore(name);
          await plantPlainOldRecord(name, 'report__g1__c2', plain);
          final backend = IndexedDbBackend(databaseName: name);
          try {
            expect(await backend.exists('__probe__'), isFalse);
            await indexedDbBackendSettled(backend);
            await backend.delete('report');
            expect(await rawStringKeys(name, 'files'), isEmpty);
          } finally {
            await backend.dispose();
          }
        },
        timeout: t(60),
      );

      test('9 the stated non-goal: with a manifest at generation 0, the rows it does '
          'not name go when the drain moves the object', () async {
        final name = _name('p22_stale_drain');
        await makeOldStore(name);
        await plantOldChunkedObject(name, 'report', chunked);
        await plantPlainOldRecord(name, 'report__g1__c0', plain);
        await plantPlainOldRecord(name, 'report__g1__c1', plain);
        final backend = IndexedDbBackend(databaseName: name);
        try {
          expect(await backend.exists('__probe__'), isFalse);
          await indexedDbBackendSettled(backend);
          expect(sha256Hex(await backend.read('report')), sha256Hex(chunked));
          expect(await rawStringKeys(name, 'files'), isEmpty);
        } finally {
          await backend.dispose();
        }
      }, timeout: t(60));
    },
  );

  group('leak check: after each change the files store holds no row of the old object', () {
    final chunked = bytesBy(2 * 64 * 1024, (i) => i % 251);
    final plain = Uint8List.fromList([7, 7, 7, 7]);

    Future<String> fixture(String label) async {
      final name = _name('p22_leak_$label');
      await makeOldStore(name);
      await plantOldChunkedObject(name, 'report', chunked);
      await plantPlainOldRecord(name, 'report__g1__c2', plain);
      return name;
    }

    Future<void> expectOnlyPlain(String name, String label) async {
      expect(await rawStringKeys(name, 'files'), isEmpty, reason: label);
    }

    /// Opens [name] with the old object held, so the open's drain skips it,
    /// then releases the hold: the change under test runs on the old object.
    Future<IndexedDbBackend> openHeld(String name) async {
      final hold = await _holdLeases(name, ['report']);
      final backend = IndexedDbBackend(databaseName: name);
      expect(await backend.exists('__probe__'), isFalse);
      await indexedDbBackendSettled(backend);
      for (final release in hold) {
        await release();
      }
      return backend;
    }

    test('write over report leaves no row of the old object', () async {
      final name = await fixture('write');
      final backend = await openHeld(name);
      try {
        await backend.write('report', Uint8List.fromList([9]));
        await expectOnlyPlain(name, 'write');
      } finally {
        await backend.dispose();
      }
    }, timeout: t(60));

    test('delete of report leaves no row of the old object', () async {
      final name = await fixture('delete');
      final backend = await openHeld(name);
      try {
        await backend.delete('report');
        await expectOnlyPlain(name, 'delete');
      } finally {
        await backend.dispose();
      }
    }, timeout: t(60));

    test('copy onto report leaves no row of the old object', () async {
      final name = await fixture('copy');
      final backend = await openHeld(name);
      try {
        await backend.write('src', Uint8List.fromList([5, 5]));
        await backend.copy('src', 'report');
        expect(await backend.read('report'), [5, 5]);
        await expectOnlyPlain(name, 'copy');
      } finally {
        await backend.dispose();
      }
    }, timeout: t(60));

    test('move onto report leaves no row of the old object', () async {
      final name = await fixture('move_onto');
      final backend = await openHeld(name);
      try {
        await backend.write('src', Uint8List.fromList([6, 6]));
        await backend.capabilities.mover!.move('src', 'report');
        expect(await backend.read('report'), [6, 6]);
        await expectOnlyPlain(name, 'move onto');
      } finally {
        await backend.dispose();
      }
    }, timeout: t(60));

    test('move of report away leaves no row of the old object', () async {
      final name = await fixture('move_away');
      final backend = await openHeld(name);
      try {
        await backend.capabilities.mover!.move('report', 'moved');
        expect(sha256Hex(await backend.read('moved')), sha256Hex(chunked));
        await expectOnlyPlain(name, 'move away');
      } finally {
        await backend.dispose();
      }
    }, timeout: t(60));

    test('the drain moving report leaves no row of the old object', () async {
      final name = await fixture('drain');
      final backend = IndexedDbBackend(databaseName: name);
      try {
        expect(await backend.exists('__probe__'), isFalse);
        await indexedDbBackendSettled(backend);
        expect(sha256Hex(await backend.read('report')), sha256Hex(chunked));
        await expectOnlyPlain(name, 'drain');
      } finally {
        await backend.dispose();
      }
    }, timeout: t(60));

    test(
      'copy then delete onto report leaves no row of the old object',
      () async {
        final name = await fixture('copy_delete_onto');
        final backend = await openHeld(name);
        try {
          await backend.write('src', Uint8List.fromList([6, 6]));
          await backend.copy('src', 'report');
          await backend.delete('src');
          expect(await backend.read('report'), [6, 6]);
          await expectOnlyPlain(name, 'copy then delete onto');
        } finally {
          await backend.dispose();
        }
      },
      timeout: t(60),
    );

    test(
      'copy then delete away from report leaves no row of the old object',
      () async {
        final name = await fixture('copy_delete_away');
        final backend = await openHeld(name);
        try {
          await backend.copy('report', 'moved');
          await backend.delete('report');
          expect(sha256Hex(await backend.read('moved')), sha256Hex(chunked));
          await expectOnlyPlain(name, 'copy then delete away');
        } finally {
          await backend.dispose();
        }
      },
      timeout: t(60),
    );
  });

  group('removal record: a change while a read is open', () {
    // Three parts: the delete below runs after the first part is delivered and
    // before the second is read, so a stream that still needs the chunks sees
    // them gone.
    final bytes = bytesBy(3 * bodyPartSize, (i) => i % 251);

    test(
      'a delete while a stream is open: the stream finishes whole, and the key '
      'stays deleted after the stream and after a reopen',
      () async {
        final name = _name('p22_delete_stream');
        await makeOldStore(name);
        await plantOldChunkedObject(name, 'k', bytes);
        final hold = await _holdLeases(name, ['k']);
        final backend = IndexedDbBackend(databaseName: name);
        final out = BytesBuilder(copy: false);
        try {
          expect(await backend.exists('__probe__'), isFalse);
          await indexedDbBackendSettled(backend);
          for (final release in hold) {
            await release();
          }
          var deleted = false;
          await for (final piece in backend.readStream('k')) {
            out.add(piece);
            if (!deleted) {
              deleted = true;
              await backend.delete('k');
            }
          }
          expect(sha256Hex(out.takeBytes()), sha256Hex(bytes));
          expect(await backend.exists('k'), isFalse);
        } finally {
          await backend.dispose();
        }
        final again = IndexedDbBackend(databaseName: name);
        try {
          expect(await again.exists('__probe__'), isFalse);
          await indexedDbBackendSettled(again);
          expect(await again.exists('k'), isFalse);
        } finally {
          await again.dispose();
        }
      },
      timeout: t(60),
    );

    /// How many rows the three-part `k` has: its chunks and its manifest.
    const rowsOfK = 3 * bodyPartSize ~/ (64 * 1024) + 1;
    final fresh = Uint8List.fromList([9, 8, 7]);

    /// The old object `k` in [name], and an instance whose drain has passed it
    /// by.
    Future<IndexedDbBackend> openOldK(String name, [Uint8List? body]) async {
      await makeOldStore(name);
      await plantOldChunkedObject(name, 'k', body ?? bytes);
      final hold = await _holdLeases(name, ['k']);
      final backend = IndexedDbBackend(databaseName: name);
      expect(await backend.exists('__probe__'), isFalse);
      await indexedDbBackendSettled(backend);
      for (final release in hold) {
        await release();
      }
      return backend;
    }

    /// Streams `k`, runs [change] after its first piece, and answers the bytes
    /// the stream delivered.
    Future<Uint8List> streamAcross(
      IndexedDbBackend backend,
      Future<void> Function() change,
    ) async {
      final out = BytesBuilder(copy: false);
      var changed = false;
      await for (final piece in backend.readStream('k')) {
        out.add(piece);
        if (changed) continue;
        changed = true;
        await change();
      }
      return out.takeBytes();
    }

    test('1 a write while a stream is open returns at once, and no row of the '
        'old object is left after the stream', () async {
      final name = _name('p22_write_stream');
      final backend = await openOldK(name);
      try {
        final out = await streamAcross(backend, () async {
          await backend.write('k', fresh).boundedStep(_bound, 'the write');
          expect(await backend.read('k'), fresh);
          expect(
            await rawStringKeys(name, 'files'),
            hasLength(rowsOfK),
            reason: 'the reader holds the named rows',
          );
        });
        expect(sha256Hex(out), sha256Hex(bytes));
        expect(await backend.read('k'), fresh);
        expect(await rawStringKeys(name, 'files'), isEmpty);
      } finally {
        await backend.dispose();
      }
    }, timeout: t(60));

    test('2 a delete while a stream is open: the key is gone at once from '
        'every lookup and listing, and no row is left after it', () async {
      final name = _name('p22_delete_rows');
      final backend = await openOldK(name);
      try {
        final out = await streamAcross(backend, () async {
          await backend.delete('k');
          expect(await backend.exists('k'), isFalse);
          expect(await backend.head('k'), isNull);
          expect(await backend.exists('k__g0__c0'), isFalse);
          expect(await _listedKeys(backend, ''), isEmpty);
          expect([await for (final e in backend.walk('')) e.key], isEmpty);
          // Nothing stands at k, so a key below it is free.
          await backend.write('k/below', fresh);
        });
        expect(sha256Hex(out), sha256Hex(bytes));
        expect(await rawStringKeys(name, 'files'), isEmpty);
      } finally {
        await backend.dispose();
      }
    }, timeout: t(60));

    test('2b a removed object below a key does not stand in the way of a '
        'write', () async {
      final name = _name('p22_key_rule');
      await makeOldStore(name);
      await plantOldChunkedObject(name, 'a/b', fresh);
      final hold = await _holdLeases(name, ['a/b']);
      final backend = IndexedDbBackend(databaseName: name);
      try {
        await backend.delete('a/b');
        expect(await rawStringKeys(name, 'files'), hasLength(2));
        await backend.write('a', fresh);
        expect(await backend.read('a'), fresh);
      } finally {
        for (final release in hold) {
          await release();
        }
        await backend.dispose();
      }
    }, timeout: t(30));

    for (final (label, change)
        in <(String, Future<void> Function(IndexedDbBackend))>[
          ('delete', (b) => b.delete('k')),
          ('write', (b) => b.write('k', fresh)),
        ]) {
      test('a $label while a plain old object of three parts streams, or is '
          'copied: every byte is of the old object', () async {
        final name = _name('p22_plain_$label');
        await makeOldStore(name);
        await plantPlainOldRecord(name, 'k', bytes);
        final hold = await _holdLeases(name, ['k']);
        final backend = IndexedDbBackend(databaseName: name);
        try {
          expect(await backend.exists('__probe__'), isFalse);
          await indexedDbBackendSettled(backend);
          final out = await streamAcross(backend, () => change(backend));
          expect(sha256Hex(out), sha256Hex(bytes));
          expect(await rawStringKeys(name, 'files'), isEmpty);

          await plantPlainOldRecord(name, 'k', bytes);
          await backend.delete('k');
          await plantPlainOldRecord(name, 'k', bytes);
          debugBeforeCopyLease = () => change(backend);
          await backend.copy('k', 'copied');
          expect(sha256Hex(await backend.read('copied')), sha256Hex(bytes));
        } finally {
          debugBeforeCopyLease = null;
          for (final release in hold) {
            await release();
          }
          await backend.dispose();
        }
      }, timeout: t(60));
    }

    test('3 a write and then a delete while a stream is open: the key never '
        'exists again', () async {
      final name = _name('p22_write_delete');
      final backend = await openOldK(name);
      try {
        final out = await streamAcross(backend, () async {
          await backend.write('k', fresh);
          await backend.delete('k');
          expect(await backend.exists('k'), isFalse);
        });
        expect(sha256Hex(out), sha256Hex(bytes));
        expect(await backend.exists('k'), isFalse);
        expect(await rawStringKeys(name, 'files'), isEmpty);
      } finally {
        await backend.dispose();
      }
      final again = IndexedDbBackend(databaseName: name);
      try {
        expect(await again.exists('k'), isFalse);
      } finally {
        await again.dispose();
      }
    }, timeout: t(60));

    test('6 a crash before the reap: the next instance sees no object, and its '
        'drain takes the rows without a notice', () async {
      final name = _name('p22_crash');
      final backend = await openOldK(name, Uint8List(3 * 64 * 1024));
      debugBeforeOldReap = (key) async => throw StateError('the tab is gone');
      try {
        await backend.delete('k');
        await indexedDbBackendSettled(backend);
        expect(await rawStringKeys(name, 'files'), hasLength(4));
      } finally {
        await backend.dispose();
      }
      debugBeforeOldReap = null;
      final drainGo = Completer<void>();
      debugBeforeDrain = () => drainGo.future;
      final notices = <String>[];
      final again = IndexedDbBackend(
        databaseName: name,
        onNotice: (notice) => notices.add(notice.message),
      );
      try {
        expect(await again.exists('k'), isFalse);
        expect(await again.exists('k__g0__c0'), isFalse);
        expect(await _listedKeys(again, ''), isEmpty);
        drainGo.complete();
        await indexedDbBackendSettled(again);
        expect(await rawStringKeys(name, 'files'), isEmpty);
        expect(await _listedKeys(again, ''), isEmpty);
        expect(notices.where((m) => m.contains('cannot read')), isEmpty);
        expect(notices.where((m) => m.contains('moved')), isEmpty);
      } finally {
        if (!drainGo.isCompleted) drainGo.complete();
        await again.dispose();
      }
    }, timeout: t(60));

    test('7 a removed object that another tab still streams: the drain leaves '
        'its rows, and they go when that stream closes', () async {
      final name = _name('p22_second_tab');
      final backend = await openOldK(name);
      final notices = <String>[];
      try {
        final out = await streamAcross(backend, () async {
          final second = IndexedDbBackend(databaseName: name);
          try {
            await second.delete('k');
          } finally {
            await second.dispose();
          }
          final third = IndexedDbBackend(
            databaseName: name,
            onNotice: (notice) => notices.add(notice.message),
          );
          try {
            expect(await third.exists('k'), isFalse);
            await indexedDbBackendSettled(third);
            expect(await rawStringKeys(name, 'files'), hasLength(rowsOfK));
          } finally {
            await third.dispose();
          }
        });
        expect(sha256Hex(out), sha256Hex(bytes));
        expect(await rawStringKeys(name, 'files'), isEmpty);
        expect(notices.where((m) => m.contains('cannot read')), isEmpty);
      } finally {
        await backend.dispose();
      }
    }, timeout: t(60));

    test('9 a write while a reader holds generation 0 takes the stale rows at '
        'once and leaves the named ones for the reap', () async {
      final name = _name('p22_stale_held');
      await makeOldStore(name);
      await plantOldChunkedObject(name, 'k', Uint8List(3 * 64 * 1024));
      await plantPlainOldRecord(name, 'k__g1__c0', fresh);
      await plantPlainOldRecord(name, 'k__g1__c1', fresh);
      final hold = await _holdLeases(name, ['k']);
      final backend = IndexedDbBackend(databaseName: name);
      try {
        await backend.write('k', fresh);
        expect(await rawStringKeys(name, 'files'), [
          'k__g0__c0',
          'k__g0__c1',
          'k__g0__c2',
          'k__manifest',
        ]);
        await indexedDbBackendSettled(backend);
      } finally {
        for (final release in hold) {
          await release();
        }
        await backend.dispose();
      }
      final again = IndexedDbBackend(databaseName: name);
      try {
        expect(await again.read('k'), fresh);
        await waitForOldStoreDrained(name, again);
        expect(await again.read('k'), fresh);
      } finally {
        await again.dispose();
      }
    }, timeout: t(60));

    test('10 the 512-chunk object, overwritten while a second tab streams it, '
        'is delivered whole', () async {
      final name = _name('p22_512');
      final large = Uint8List(512 * 64 * 1024);
      for (var i = 0; i < large.length; i++) {
        large[i] = i % 251;
      }
      final backend = await openOldK(name, large);
      try {
        final out = await streamAcross(backend, () async {
          final second = IndexedDbBackend(databaseName: name);
          try {
            await second.write('k', fresh);
          } finally {
            await second.dispose();
          }
        });
        expect(sha256Hex(out), sha256Hex(large));
        expect(await backend.read('k'), fresh);
        expect(await rawStringKeys(name, 'files'), isEmpty);
      } finally {
        await backend.dispose();
      }
    }, timeout: t(60));

    test('a delete while the drain holds the object leaves no row: the move '
        'that gives up takes them', () async {
      final name = _name('p22_drain_holds');
      await makeOldStore(name);
      await plantOldChunkedObject(name, 'k', Uint8List(3 * 64 * 1024));
      final reached = Completer<void>();
      final leave = Completer<void>();
      debugBeforeOldMoveCommit = (key) async {
        if (reached.isCompleted) return;
        reached.complete();
        await leave.future;
      };
      final backend = IndexedDbBackend(databaseName: name);
      final second = IndexedDbBackend(databaseName: name);
      try {
        expect(await backend.exists('__probe__'), isFalse);
        await reached.future.boundedStep(_bound, 'the drain holds k');
        await second.delete('k');
        await indexedDbBackendSettled(second);
        leave.complete();
        await indexedDbBackendSettled(backend);
        expect(await backend.exists('k'), isFalse);
        expect(await rawStringKeys(name, 'files'), isEmpty);
      } finally {
        if (!leave.isCompleted) leave.complete();
        await second.dispose();
        await backend.dispose();
      }
    }, timeout: t(60));

    test('a 1.0.0 object whose own metadata has the name cellar.removed is an '
        'object', () async {
      final name = _name('p22_caller_name');
      await makeOldStore(name);
      const own = {'cellar.removed': '1'};
      await plantOldChunkedObject(name, 'full', fresh, metadata: own);
      await plantOldChunkedObject(name, 'none', Uint8List(0), metadata: own);
      final hold = await _holdLeases(name, ['full', 'none']);
      final backend = IndexedDbBackend(databaseName: name);
      try {
        expect(await backend.read('full'), fresh);
        expect(await backend.read('none'), isEmpty);
        expect((await backend.head('none'))!.metadata, own);
        expect(await _listedKeys(backend, ''), ['full', 'none']);
        await indexedDbBackendSettled(backend);
      } finally {
        for (final release in hold) {
          await release();
        }
        await backend.dispose();
      }
      final again = IndexedDbBackend(databaseName: name);
      try {
        expect(await again.exists('__probe__'), isFalse);
        await waitForOldStoreDrained(name, again);
        expect(await again.read('full'), fresh);
        expect(await again.read('none'), isEmpty);
      } finally {
        await again.dispose();
      }
    }, timeout: t(60));

    test('a removed object with a plain record at its own key: the plain one '
        'answers, and moving it leaves the rows a reader holds', () async {
      final name = _name('p22_both_kinds');
      await makeOldStore(name);
      await plantOldChunkedObject(
        name,
        'k',
        Uint8List(3 * 64 * 1024),
        generation: 2,
      );
      await plantPlainOldRecord(name, 'k', fresh);
      final reader = await holdLock(
        globalLockManager()!,
        generationLockName(name, 'v1:2:k'),
        shared: true,
      );
      final drainGo = Completer<void>();
      debugBeforeDrain = () => drainGo.future;
      final backend = IndexedDbBackend(databaseName: name);
      try {
        await backend.delete('k');
        expect(await backend.read('k'), fresh);
        drainGo.complete();
        await indexedDbBackendSettled(backend);
        expect(await backend.read('k'), fresh);
        expect(await rawStringKeys(name, 'files'), [
          'k__g2__c0',
          'k__g2__c1',
          'k__g2__c2',
          'k__manifest',
        ]);
      } finally {
        if (!drainGo.isCompleted) drainGo.complete();
        await reader!();
        await backend.dispose();
      }
    }, timeout: t(60));
  });

  group('prefix delete: over the rows of old objects', () {
    final three = Uint8List.fromList(List.generate(300, (i) => i % 251));
    final plain = Uint8List.fromList([7, 7, 7]);

    /// [name] with `k` as three chunks, and an instance whose drain has passed
    /// it by; [plant] adds rows first.
    Future<IndexedDbBackend> openK(
      String name, [
      Future<void> Function()? plant,
    ]) async {
      await makeOldStore(name);
      await plantOldChunkedObject(name, 'k', three, chunkSize: 100);
      await plant?.call();
      final hold = await _holdLeases(name, ['k', 'caller__manifest']);
      final backend = IndexedDbBackend(databaseName: name);
      expect(await backend.exists('__probe__'), isFalse);
      await indexedDbBackendSettled(backend);
      for (final release in hold) {
        await release();
      }
      return backend;
    }

    for (final prefix in ['k__g0', 'k__m', 'k__']) {
      test('a prefix $prefix that covers rows of k and not k leaves k whole, '
          'and does not list it', () async {
        final name = _name('p22_prefix_part');
        final backend = await openK(
          name,
          () => plantPlainOldRecord(name, 'k__g1__c0', plain),
        );
        try {
          expect(await _listedKeys(backend, prefix), isEmpty);
          await backend.deletePrefix(prefix);
          await indexedDbBackendSettled(backend);
          expect(await backend.read('k'), three);
          expect(
            await rawStringKeys(name, 'files'),
            containsAll(['k__g0__c0', 'k__g0__c1', 'k__g0__c2', 'k__manifest']),
          );
          // No manifest names it, so the prefix that covers it takes it.
          expect(
            await rawGet(name, 'files', 'k__g1__c0'.toJS),
            prefix == 'k__' ? isNull : isNotNull,
          );
        } finally {
          await backend.dispose();
        }
      }, timeout: t(30));
    }

    test('a chunk-shaped plain record under the prefix goes', () async {
      final name = _name('p22_prefix_plain');
      final backend = await openK(
        name,
        () => plantPlainOldRecord(name, 'd__g0__c0', plain),
      );
      try {
        expect(await backend.exists('d__g0__c0'), isTrue);
        await backend.deletePrefix('d');
        expect(await backend.exists('d__g0__c0'), isFalse);
        expect(await backend.read('k'), three);
      } finally {
        await backend.dispose();
      }
    }, timeout: t(30));

    test('a prefix that covers k takes it at once, and the reap leaves no row '
        'of it', () async {
      final name = _name('p22_prefix_whole');
      final backend = await openK(
        name,
        () => plantPlainOldRecord(name, 'k__g1__c0', plain),
      );
      try {
        await backend.deletePrefix('k');
        expect(await backend.exists('k'), isFalse);
        expect(await _listedKeys(backend, ''), isEmpty);
        await indexedDbBackendSettled(backend);
        expect(await rawStringKeys(name, 'files'), isEmpty);
      } finally {
        await backend.dispose();
      }
    }, timeout: t(30));

    test('4 a prefix delete while a stream of k is open: the stream delivers '
        'the whole object, and no row is left after it', () async {
      final name = _name('p22_prefix_stream');
      final bytes = Uint8List(3 * bodyPartSize);
      for (var i = 0; i < bytes.length; i++) {
        bytes[i] = i % 251;
      }
      await makeOldStore(name);
      await plantOldChunkedObject(name, 'k', bytes);
      final hold = await _holdLeases(name, ['k']);
      final backend = IndexedDbBackend(databaseName: name);
      try {
        expect(await backend.exists('__probe__'), isFalse);
        await indexedDbBackendSettled(backend);
        for (final release in hold) {
          await release();
        }
        final out = BytesBuilder(copy: false);
        var deleted = false;
        await for (final piece in backend.readStream('k')) {
          out.add(piece);
          if (deleted) continue;
          deleted = true;
          await backend.deletePrefix('k');
          await indexedDbBackendSettled(backend);
          expect(await backend.exists('k'), isFalse);
        }
        expect(sha256Hex(out.takeBytes()), sha256Hex(bytes));
        expect(await rawStringKeys(name, 'files'), isEmpty);
      } finally {
        await backend.dispose();
      }
    }, timeout: t(60));

    test('a prefix over 10000 chunk rows of a live object reads its manifest '
        'once and no chunk', () async {
      final name = _name('p22_prefix_count');
      await makeOldStore(name);
      await _plantManyChunks(name, 'k', 10000);
      final hold = await _holdLeases(name, ['k']);
      final backend = IndexedDbBackend(databaseName: name);
      try {
        expect(await backend.exists('__probe__'), isFalse);
        await indexedDbBackendSettled(backend);
        final reads = _countValueReads();
        await backend.deletePrefix('k__g0');
        await indexedDbBackendSettled(backend);
        expect(reads(), ['get k__manifest']);
        _restorePatches();
        expect(await rawAllKeys(name, 'files'), hasLength(10001));
      } finally {
        _restorePatches();
        for (final release in hold) {
          await release();
        }
        await backend.dispose();
      }
    }, timeout: t(60));

    test('a plain record at caller__manifest goes with its prefix', () async {
      final name = _name('p22_prefix_caller');
      final backend = await openK(
        name,
        () => plantPlainOldRecord(name, 'caller__manifest', plain),
      );
      try {
        expect(await backend.read('caller__manifest'), plain);
        await backend.deletePrefix('caller');
        expect(await backend.exists('caller__manifest'), isFalse);
        expect(await rawGet(name, 'files', 'caller__manifest'.toJS), isNull);
      } finally {
        await backend.dispose();
      }
    }, timeout: t(30));

    test('a manifest that cannot be parsed goes with its chunks under its '
        'prefix, and its chunks stay under a prefix that is not its '
        'own', () async {
      final name = _name('p22_prefix_damaged');
      final damaged =
          <String, Object?>{
                'metadata': <String, Object?>{
                  'generation': '0',
                  'chunkCount': '1',
                  'totalSize': '3',
                },
              }.jsify()!
              as JSObject;
      final backend = await openK(name, () async {
        await plantPlainOldRecord(name, 'bad__g0__c0', plain);
        await rawPut(name, 'files', 'bad__manifest'.toJS, damaged);
      });
      try {
        await backend.deletePrefix('bad__g0');
        expect(await rawGet(name, 'files', 'bad__g0__c0'.toJS), isNotNull);
        await backend.deletePrefix('bad');
        expect(await rawGet(name, 'files', 'bad__g0__c0'.toJS), isNull);
        expect(await rawGet(name, 'files', 'bad__manifest'.toJS), isNull);
      } finally {
        await backend.dispose();
      }
    }, timeout: t(30));
  });

  group('pins: a chunk-shaped row that no manifest names', () {
    const keys = ['d__g0__c0', 'keep__g0__c0', 'orphan__g0__c0'];

    test('is read, replaced and deleted by its key, is in no listing and no '
        'total, and the drain leaves it', () async {
      final name = _name('p22_pin_unnamed');
      await makeOldStore(name);
      for (final key in keys) {
        await plantPlainOldRecord(name, key, _bytesOf('1.0.0 $key'));
      }
      await plantPlainOldRecord(name, 'seen', _bytesOf('four'));
      final backend = IndexedDbBackend(databaseName: name);
      try {
        expect(await _listedKeys(backend, ''), ['seen']);
        expect(await _listedKeys(backend, 'orphan'), isEmpty);
        expect(await _listedTotal(backend), 4);
        await indexedDbBackendSettled(backend);
        expect(await rawStringKeys(name, 'files'), keys);
        for (final key in keys) {
          expect(await backend.read(key), _bytesOf('1.0.0 $key'));
        }
        expect(await _listedKeys(backend, ''), ['seen']);
        expect(await _listedTotal(backend), 4);

        await backend.write('d__g0__c0', _bytesOf('new'));
        expect(await backend.read('d__g0__c0'), _bytesOf('new'));
        await backend.delete('keep__g0__c0');
        expect(await backend.exists('keep__g0__c0'), isFalse);
        expect(await rawStringKeys(name, 'files'), ['orphan__g0__c0']);
        // Written again under its key, it is an ordinary object.
        expect(await _listedKeys(backend, ''), ['d__g0__c0', 'seen']);
      } finally {
        await backend.dispose();
      }
    }, timeout: t(30));

    test('a plain record at caller__manifest is listed, read by its key and '
        'moved with its bytes', () async {
      final name = _name('p22_pin_manifest');
      await makeOldStore(name);
      final bytes = _bytesOf('a caller object');
      await plantPlainOldRecord(name, 'caller__manifest', bytes);
      final hold = await _holdLeases(name, ['caller__manifest']);
      final backend = IndexedDbBackend(databaseName: name);
      try {
        expect(await _listedKeys(backend, ''), ['caller__manifest']);
        expect(await backend.read('caller__manifest'), bytes);
        expect(await backend.exists('caller'), isFalse);
        await indexedDbBackendSettled(backend);
      } finally {
        for (final release in hold) {
          await release();
        }
        await backend.dispose();
      }
      final again = IndexedDbBackend(databaseName: name);
      try {
        expect(await again.exists('__probe__'), isFalse);
        await waitForOldStoreDrained(name, again);
        expect(await rawObjectKeys(name), ['caller__manifest']);
        expect(await again.read('caller__manifest'), bytes);
      } finally {
        await again.dispose();
      }
    }, timeout: t(30));
  });

  group('walks: a walk of files asks for no chunk value', () {
    const reader = IndexedDbFrom1Reader();

    Future<web.IDBDatabase> openWalked(String label) async {
      final name = _name('p22_walk_$label');
      await makeOldStore(name);
      await _plantManyChunks(name, 'k', 600);
      await plantPlainOldRecord(name, 'orphan__g0__c0', _bytesOf('o'));
      await plantPlainOldRecord(name, 'z', _bytesOf('z'));
      final db = await _openDb(name);
      addTearDown(() => db.close());
      return db;
    }

    /// What [IndexedDbFrom1Reader.firstUnderIn] answers for [prefix].
    Future<String?> firstUnder(web.IDBDatabase db, String prefix) {
      final found = Completer<String?>();
      final tx = db.transaction('files'.toJS, 'readonly');
      tx.onabort = ((web.Event _) {
        if (!found.isCompleted) found.completeError(ReadError(prefix));
      }).toJS;
      reader.firstUnderIn(_RawOldTx(tx), prefix, found.complete);
      return found.future;
    }

    test('listUnder, unknownKeys, removedUnder and firstUnderIn over 600 chunk '
        'rows', () async {
      final db = await openWalked('count');
      final reads = _countValueReads();
      final listed = await reader.listUnder(db, '', limit: 64);
      expect([for (final object in listed.objects) object.key], ['k', 'z']);
      expect(await reader.unknownKeys(db), isEmpty);
      expect(await reader.removedUnder(db, ''), isEmpty);
      expect(await firstUnder(db, ''), 'k');
      expect(reads().toSet(), {'get k__manifest', 'get z'});
    }, timeout: t(30));

    test('a row the browser gives no value for fails the walk with ReadError, '
        'and one answer of nothing alone does not', () async {
      final db = await openWalked('nothing');
      final walks = <Future<void> Function()>[
        () => reader.listUnder(db, '', limit: 64),
        () => reader.unknownKeys(db),
        () => reader.removedUnder(db, ''),
        () => firstUnder(db, ''),
      ];
      for (final walk in walks) {
        _answerNothingOnGet('k__manifest', [1]);
        await walk();
        _restorePatches();
        _answerNothingOnGet('k__manifest', [1, 2]);
        await expectLater(walk(), throwsA(isA<ReadError>()));
        _restorePatches();
      }
    }, timeout: t(30));

    test('the 1024-chunk object is streamed whole while the drain '
        'runs', () async {
      final name = _name('p22_1024');
      await makeOldStore(name);
      await _plantManyChunks(name, 'big', 1024, chunkSize: 64 * 1024);
      final backend = IndexedDbBackend(databaseName: name);
      final other = IndexedDbBackend(databaseName: name);
      try {
        expect(await other.exists('__probe__'), isFalse);
        var at = 0;
        var wrong = 0;
        await for (final piece in backend.readStream('big')) {
          for (final byte in piece) {
            if (byte != at % 251) wrong++;
            at++;
          }
        }
        expect(at, 1024 * 64 * 1024);
        expect(wrong, 0);
        await indexedDbBackendSettled(other);
      } finally {
        await other.dispose();
        await backend.dispose();
      }
    }, timeout: t(60));
  });

  group('the drain counts each object it gives up on', () {
    Future<(String, List<String>)> drained(
      String label, {
      Future<void> Function(String name)? before,
    }) async {
      final name = _name('p22_count_$label');
      await makeOldStore(name);
      for (final key in ['a', 'b', 'c']) {
        await _plantChunked(name, key, _bytesOf('old bytes of $key'));
      }
      await before?.call(name);
      final notices = <String>[];
      final backend = IndexedDbBackend(
        databaseName: name,
        onNotice: (notice) => notices.add(notice.message),
      );
      try {
        expect(await backend.exists('__probe__'), isFalse);
        await indexedDbBackendSettled(backend);
      } finally {
        _restorePatches();
        await backend.dispose();
      }
      return (name, notices);
    }

    test('a chunk the browser gives no value for: the objects after it move, '
        'and the notice counts it', () async {
      final (name, notices) = await drained(
        'read',
        before: (_) async => _answerNothingOnGet('b__g0__c0', [1, 2]),
      );
      expect(await rawObjectKeys(name), ['a', 'c']);
      expect(notices.single, contains('2 were moved; 1 could not be moved'));
    }, timeout: t(30));

    test('a commit that finds the object still old is counted', () async {
      final (name, notices) = await drained(
        'commit',
        before: (name) async {
          debugBeforeOldMoveCommit = (key) async {
            if (key != 'b') return;
            await rawPut(name, 'objects', 'b'.toJS, JSObject());
          };
        },
      );
      expect(await rawStringKeys(name, 'files'), ['b__g0__c0', 'b__manifest']);
      expect(notices.single, contains('2 were moved; 1 could not be moved'));
    }, timeout: t(30));

    test('a full store: every object that stays old is counted', () async {
      final (_, notices) = await drained(
        'full',
        before: (_) async => _RefuseWrites().install(),
      );
      expect(notices.single, contains('0 were moved; 3 could not be moved'));
    }, timeout: t(30));

    const passedBy =
        '1 were held by a read or by another tab and are left to it or to a '
        'later open';

    /// Opens a store of [keys] with a read of `k` that holds its object until
    /// the drain has ended, then answers the notices of that open. The read
    /// ends with the whole old bytes, `k` still reads after it, and a reopen
    /// with no reader moves it.
    Future<List<String>> readThrough(String label, List<String> keys) async {
      final name = _name('p22_passed_$label');
      await makeOldStore(name);
      for (final key in keys) {
        await _plantChunked(name, key, _bytesOf('old bytes of $key'));
      }
      final drainGo = Completer<void>();
      debugBeforeDrain = () => drainGo.future;
      final readHolds = Completer<void>();
      final readGo = Completer<void>();
      debugOldLeaseHeld = (key) async {
        if (key != 'k' || readHolds.isCompleted) return;
        readHolds.complete();
        await readGo.future;
      };
      final notices = <String>[];
      final backend = IndexedDbBackend(
        databaseName: name,
        onNotice: (notice) => notices.add(notice.message),
      );
      try {
        final reading = backend.read('k');
        await readHolds.future.boundedStep(_bound, 'the read holds k');
        drainGo.complete();
        await indexedDbBackendSettled(backend);
        readGo.complete();
        expect(await reading, _bytesOf('old bytes of k'));
        expect(await rawStringKeys(name, 'files'), [
          'k__g0__c0',
          'k__manifest',
        ]);
        expect(await backend.read('k'), _bytesOf('old bytes of k'));
      } finally {
        if (!drainGo.isCompleted) drainGo.complete();
        if (!readGo.isCompleted) readGo.complete();
        await backend.dispose();
      }
      debugBeforeDrain = null;
      debugOldLeaseHeld = null;
      final again = IndexedDbBackend(databaseName: name);
      try {
        expect(await again.exists('__probe__'), isFalse);
        await waitForOldStoreDrained(name, again);
        expect(await again.read('k'), _bytesOf('old bytes of k'));
      } finally {
        await again.dispose();
      }
      return notices;
    }

    test('an object that a reader holds is counted as held', () async {
      final notices = await readThrough('three', ['a', 'k', 'z']);
      expect(notices.single, endsWith('2 were moved; $passedBy'));
    }, timeout: t(30));

    test('an object that a reader holds is told of when it is the only old '
        'one', () async {
      final notices = await readThrough('alone', ['k']);
      expect(notices.single, endsWith(passedBy));
      expect(notices.single, isNot(contains('were moved')));
    }, timeout: t(30));

    test('an object that another tab is moving is counted as held, and that '
        'tab moves it', () async {
      final name = _name('p22_passed_tab');
      await makeOldStore(name);
      for (final key in ['a', 'k']) {
        await _plantChunked(name, key, _bytesOf('old bytes of $key'));
      }
      final moving = Completer<void>();
      final leave = Completer<void>();
      debugBeforeOldMoveCommit = (key) async {
        if (key != 'a' || moving.isCompleted) return;
        moving.complete();
        await leave.future;
      };
      final notices = <String>[];
      final one = IndexedDbBackend(databaseName: name);
      final two = IndexedDbBackend(
        databaseName: name,
        onNotice: (notice) => notices.add(notice.message),
      );
      try {
        expect(await one.exists('__probe__'), isFalse);
        await moving.future.boundedStep(_bound, 'the first tab moves a');
        expect(await two.exists('__probe__'), isFalse);
        await indexedDbBackendSettled(two);
        expect(notices.single, endsWith('1 were moved; $passedBy'));
        leave.complete();
        await waitForOldStoreDrained(name, one);
        expect(await two.read('a'), _bytesOf('old bytes of a'));
      } finally {
        if (!leave.isCompleted) leave.complete();
        await two.dispose();
        await one.dispose();
      }
    }, timeout: t(30));

    test('two tabs opened together with nobody reading: no notice says that an '
        'object is being read or stays, and none is left', () async {
      for (var run = 0; run < 10; run++) {
        final name = _name('p22_passed_together');
        await makeOldStore(name);
        for (final key in ['a', 'b', 'c', 'd']) {
          await _plantChunked(name, key, _bytesOf('old bytes of $key'));
        }
        final notices = <String>[];
        final tabs = [
          for (var i = 0; i < 2; i++)
            IndexedDbBackend(
              databaseName: name,
              onNotice: (notice) => notices.add(notice.message),
            ),
        ];
        try {
          await Future.wait([for (final tab in tabs) tab.exists('__probe__')]);
          await waitForOldStoreDrained(name, tabs.first, tabs.last);
          for (final notice in notices) {
            expect(notice, isNot(contains('being read')));
            expect(notice, isNot(contains('stay')));
            if (notice.contains('held by')) {
              expect(
                notice,
                endsWith(
                  ' were held by a read or by another tab and are left to it '
                  'or to a later open',
                ),
              );
            }
          }
        } finally {
          for (final tab in tabs) {
            await tab.dispose();
          }
        }
      }
    }, timeout: t(60));

    test('with nothing passed by, the notice says what moved and no '
        'more', () async {
      final (_, notices) = await drained('plain');
      expect(notices, [
        'this store held objects in an older layout; 3 were moved',
      ]);
    }, timeout: t(30));
  });

  group('a generation collision', () {
    test('moveNow leaves the old object unmoved and writes nothing', () async {
      final name = _name('collision');
      await makeOldStore(name);
      await rawPut(
        name,
        'files',
        'k__manifest'.toJS,
        <String, Object?>{
              'writtenAt': 1000,
              'metadata': <String, Object?>{
                'generation': '0',
                'chunkCount': '1',
                'totalSize': '1',
              },
            }.jsify()!
            as JSObject,
      );
      // A build opens and upgrades the store first, with its drain held: the
      // 2.0.0 stores exist beside the old record, and nothing moves before the
      // test's own move.
      final drainHeld = Completer<void>();
      debugBeforeDrain = () => drainHeld.future;
      final built = IndexedDbBackend(databaseName: name);
      await indexedDbBackendOpening(built);
      debugBeforeDrain = null;
      final db = await _openDb(name);
      final host = _NullLockHost(db);
      try {
        final rung = await openOldObjects(host, born: 1);
        expect(rung, isNotNull);
        expect(await rung!.moveNow('k'), OldMove.changed);
        expect(host.writes, 0, reason: 'nothing is written on a collision');
        expect(await rawGet(name, 'objects', 'k'.toJS), isNull);
      } finally {
        db.close();
        await host.dispose();
        // The dispose ends the drain, which waits for the test until now.
        final gone = built.dispose();
        drainHeld.complete();
        await gone;
      }
    }, timeout: t(20));
  });

  group('wall 12: a reader stays in its spaces', () {
    test('a reader that asks OldTx for a store outside its spaces gets an '
        'error', () async {
      final name = _name('reader_spaces');
      await makeOldStore(name);
      final db = await _openDb(name);
      final host = _NullLockHost(db);
      try {
        final engine = OldObjectsEngine(host, [const _CrossSpaceReader()]);
        expect(
          () => engine.removeIn(_NeverOldTx(), 'k'),
          throwsA(
            isA<StateError>().having(
              (error) => error.message,
              'message',
              contains('outside its spaces'),
            ),
          ),
        );
      } finally {
        db.close();
        await host.dispose();
      }
    }, timeout: t(20));
  });

  group('wall 14: F12 for each IndexedDB store fixture', () {
    for (final (label, store) in _fixtures) {
      test('$label: caller records with old-looking keys are byte for byte '
          'after the drain', () async {
        final name = _name('f12_fixture');
        await loadStoreFixture(name, store);
        final orphan = Uint8List.fromList([11, 22, 33, 44]);
        final caller = Uint8List.fromList([55, 66, 77, 88, 99]);
        await plantPlainOldRecord(name, 'orphan__g0__c0', orphan);
        await plantPlainOldRecord(name, 'caller__manifest', caller);

        final backend = IndexedDbBackend(databaseName: name);
        try {
          expect(await backend.exists('__probe__'), isFalse);
          await indexedDbBackendSettled(backend);

          // The orphan chunk row is not provably old: it stays, byte for byte.
          final raw = await rawGet(name, 'files', 'orphan__g0__c0'.toJS);
          expect(raw, isNotNull);
          final map = (raw! as JSObject).dartify()! as Map;
          expect(List<int>.from(map['body']! as List), orphan);

          // The plain record whose key ends in __manifest is a caller object;
          // the drain moves it and its bytes are unchanged.
          expect(await backend.read('caller__manifest'), caller);

          for (final obj in store.objects) {
            await _expectObject(backend, obj);
          }
          final fresh = Uint8List.fromList([7, 8, 9]);
          await backend.write('caller__g0__c0', fresh);
          expect(await backend.read('caller__g0__c0'), fresh);
        } finally {
          await backend.dispose();
        }
      }, timeout: t(30));
    }
  });

  group('wall 15: every registered reader layout beside the current one', () {
    // One seeder per registered reader format. A second reader joins this
    // test by being listed in indexedDbReaders and here; the test fails
    // until its layout has a seeder, so no registered layout goes
    // unexercised.
    final seeders = <int, Future<void> Function(String)>{
      1: (name) => loadStoreFixture(name, defaultStackStore),
    };

    test('a store holding objects in every reader space and the current '
        'one opens, drains and passes the contract', () async {
      expect(seeders.keys.toSet(), {
        for (final reader in indexedDbReaders) reader.format,
      }, reason: 'every registered reader needs a seeder in this test');
      final name = _name('three_layouts');
      final currentBytes = Uint8List.fromList(
        List.generate(300, (i) => i % 251),
      );
      final currentReservedKey = Uint8List.fromList([1, 2, 3, 4]);
      for (final reader in indexedDbReaders) {
        await seeders[reader.format]!(name);
      }
      // One current-layout object beside the old layouts; its key also looks
      // like an old hidden record.
      await plantCurrentObject(
        name,
        key: 'current/one',
        bytes: currentBytes,
        contentType: 'text/plain',
        metadata: const {'m': '1'},
      );
      await plantCurrentObject(
        name,
        key: 'current/a__manifest',
        bytes: currentReservedKey,
      );

      final backend = IndexedDbBackend(databaseName: name);
      try {
        expect(await backend.exists('__probe__'), isFalse);
        await indexedDbBackendSettled(backend);

        // Every reader layout's objects read byte for byte alongside the
        // current store's.
        for (final obj in defaultStackStore.objects) {
          expect(await backend.head(obj.key), isNotNull, reason: obj.key);
          await _expectObject(backend, obj);
        }
        expect(await backend.read('current/one'), currentBytes);
        expect(await backend.read('current/a__manifest'), currentReservedKey);
        final info = (await backend.head('current/one'))!;
        expect(info.contentType, 'text/plain');
        expect(info.metadata, {'m': '1'});

        // The contract over the mixed store: write, stream, list, page,
        // copy, move, range read and delete.
        final later = Uint8List.fromList(List.generate(120, (i) => i % 13));
        await backend.write('later/object', later);
        expect(await backend.read('later/object'), later);
        expect(
          await backend.readRange('later/object', start: 10, length: 20),
          later.sublist(10, 30),
        );
        await backend.copy('later/object', 'later/copy');
        await backend.capabilities.mover!.move('later/copy', 'later/moved');
        expect(await backend.read('later/moved'), later);
        final allKeys = [for (final entry in await backend.list('')) entry.key]
          ..sort();
        expect(
          allKeys,
          containsAll([
            ...defaultStackStore.objects.map((o) => o.key),
            'current/one',
            'current/a__manifest',
            'later/object',
            'later/moved',
          ]),
        );
        final pageKeys = <String>[];
        String? cursor;
        do {
          final page = await backend.listPage(
            'later/',
            cursor: cursor,
            limit: 1,
          );
          pageKeys.addAll([for (final entry in page.entries) entry.key]);
          cursor = page.cursor;
        } while (cursor != null);
        expect(pageKeys, ['later/moved', 'later/object']..sort());
        await backend.delete('later/object');
        expect(await backend.exists('later/object'), isFalse);
        expect(await backend.read('later/moved'), later);

        // Every reader space is empty after the drain; current stays.
        for (final reader in indexedDbReaders) {
          for (final space in reader.spaces) {
            expect(
              await rawAllKeys(name, space),
              isEmpty,
              reason: '${reader.format} space $space was drained',
            );
          }
        }
        expect(
          await rawStringKeys(name, indexedDbObjectsStore),
          containsAll(['current/one', 'current/a__manifest']),
        );
      } finally {
        await backend.dispose();
      }
    }, timeout: t(40));
  });

  group('the key rule beside an older pair', () {
    test(
      'a write, a stream write, a copy and a move onto each key of the pair '
      'are placed and a new key below it is refused, drain held or done',
      () async {
        final held = await _runPair(_name('pair_held'), drained: false);
        final done = await _runPair(_name('pair_drained'), drained: true);
        expect(done, held, reason: 'a held drain and a done one answer alike');
        expect(held, [
          ...List.filled(8, 'ok'),
          ...List.filled(3, 'error KeyConflictError'),
          'a/b: source t',
          'a/b/c: source t',
        ]);
      },
      timeout: t(60),
    );
  });

  group('an old object read while the drain changes it', () {
    final ops = <(String, Future<Object?> Function(IndexedDbBackend))>[
      ('read', (b) => b.read('k')),
      ('readRange', (b) => b.readRange('k', start: 0, length: 14)),
      (
        'readStream',
        (b) async {
          final out = <int>[];
          await for (final chunk in b.readStream('k')) {
            out.addAll(chunk);
          }
          return Uint8List.fromList(out);
        },
      ),
      (
        'copy',
        (b) async {
          await b.copy('k', 'k2');
          return b.read('k2');
        },
      ),
    ];
    for (final variant in ['moved', 'overwritten', 'deleted']) {
      for (final (label, op) in ops) {
        test(
          '$label while its object is $variant after the read chose it',
          () async {
            final outcome = await _opAcrossChange(
              _name('lookup_${label}_$variant'),
              op,
              variant,
            );
            if (variant == 'deleted') {
              expect(outcome.error, isA<ObjectNotFoundError>());
              expect(outcome.value, isNull);
              return;
            }
            expect(outcome.error, isNull, reason: '$label answered an error');
            final expected = variant == 'moved'
                ? _bytesOf('old bytes of k')
                : _bytesOf('NEW');
            expect(outcome.value, expected, reason: '$label, $variant');
          },
          timeout: t(30),
        );
      }
    }
  });

  group('an old record that cannot be parsed', () {
    // Each shape has the time that makes it a plain record, and one field no
    // object of 1.0.0 has.
    final shapes = <String, JSObject Function()>{
      'a body that is no bytes': () {
        final record = JSObject();
        record['body'] = 'not bytes'.toJS;
        record['metadata'] = JSObject();
        record['writtenAt'] = 1700000000000.toJS;
        return record;
      },
      'metadata that is no text': () {
        final metadata = JSObject()..['a'] = 5.toJS;
        final record = JSObject();
        record['body'] = Uint8List.fromList([1]).toJS;
        record['metadata'] = metadata;
        record['writtenAt'] = 1700000000000.toJS;
        return record;
      },
    };
    var n = 0;
    for (final MapEntry(key: shape, value: record) in shapes.entries) {
      Future<(IndexedDbBackend, List<String>)> open() async {
        final name = _name('unparsed_${n++}');
        await makeOldStore(name);
        await rawPut(name, 'files', 'bad/x'.toJS, record());
        await plantPlainOldRecord(name, 'g1', _bytesOf('good one'));
        await plantPlainOldRecord(name, 'g2', _bytesOf('good two'));
        final notices = <String>[];
        final backend = IndexedDbBackend(
          databaseName: name,
          onNotice: (notice) => notices.add(notice.message),
        );
        addTearDown(backend.dispose);
        return (backend, notices);
      }

      test(
        '$shape: the objects after it move, and a notice names it',
        () async {
          final (backend, notices) = await open();
          await backend.exists('__probe__');
          await indexedDbBackendSettled(backend);
          expect(await backend.read('g1'), _bytesOf('good one'));
          expect(await backend.read('g2'), _bytesOf('good two'));
          expect(
            notices.where((m) => m.contains('2 were moved')),
            hasLength(1),
          );
          expect(notices.where((m) => m.contains('"bad/x"')), hasLength(1));
        },
        timeout: t(30),
      );

      test('$shape: every call on it ends, and a prefix delete removes '
          'it', () async {
        final (backend, _) = await open();
        final damaged = throwsA(isA<CorruptedObjectError>());
        await expectLater(backend.read('bad/x'), damaged);
        await expectLater(backend.head('bad/x'), damaged);
        final page = await backend.listPage('', limit: 9, withInfo: true);
        expect(page.entries.map((entry) => entry.key), ['bad/x', 'g1', 'g2']);
        expect(page.entries.first.info, isNull);
        await expectLater(
          backend.write('bad', _bytesOf('above')),
          throwsA(isA<KeyConflictError>()),
        );
        await backend.deletePrefix('bad/x');
        await backend.write('bad', _bytesOf('above'));
        expect(await backend.read('bad'), _bytesOf('above'));
      }, timeout: t(30));
    }
  });

  group('a change waits for a move it meets', () {
    final changes = <(String, Future<Object?> Function(IndexedDbBackend))>[
      (
        'replaceMetadata',
        (b) async {
          await b.replaceMetadata('k', contentType: 'text/changed');
          return 'ok';
        },
      ),
      (
        'move',
        (b) async {
          await b.capabilities.mover!.move('k', 'm');
          return 'ok';
        },
      ),
      (
        'stamp',
        (b) async {
          await b.capabilities.ageStamps!.stamp(
            'k',
            agedFrom: DateTime.utc(2025),
            ifMatch: 't${DateTime.utc(2024, 5, 6).millisecondsSinceEpoch}',
          );
          return 'ok';
        },
      ),
      (
        'materialize',
        (b) async {
          final made = await b.capabilities.materializer!.materialize('k');
          await made.dispose();
          return 'ok';
        },
      ),
      (
        'copy',
        (b) async {
          await b.copy('k', 'c');
          return 'ok';
        },
      ),
    ];
    for (final (label, change) in changes) {
      test('$label queues for the lease a drain holds, then answers ok when it '
          'lets go', () async {
        final name = _name('waits_$label');
        await makeOldStore(name);
        await _plantChunked(name, 'k', _bytesOf('old bytes of k'));
        final committed = Completer<void>();
        final leave = Completer<void>();
        debugBeforeOldMoveCommit = (key) async {
          if (key != 'k' || committed.isCompleted) return;
          committed.complete();
          await leave.future;
        };
        final backend = IndexedDbBackend(databaseName: name);
        try {
          expect(await backend.exists('__probe__'), isFalse);
          await committed.future.boundedStep(_bound, 'the drain holds k');
          final outcome = change(backend)
              .then<({Object? value, Object? error})>(
                (value) => (value: value, error: null),
                onError: (Object error) => (value: null, error: error),
              );
          await _untilQueued(generationLockName(name, 'v1:0:k'));
          leave.complete();
          final result = await outcome;
          expect(result.error, isNull, reason: '$label answered an error');
        } finally {
          if (!leave.isCompleted) leave.complete();
          debugBeforeOldMoveCommit = null;
          await backend.dispose();
        }
      }, timeout: t(40));
    }
  });

  group('a change that waits meets what another instance left', () {
    for (final variant in ['overwritten', 'overwrittenWithEtag', 'deleted']) {
      test('$variant while the change waits for the lease', () async {
        final name = _name('meets_$variant');
        await makeOldStore(name);
        await _plantChunked(name, 'k', _bytesOf('old bytes of k'));
        final committed = Completer<void>();
        final leave = Completer<void>();
        debugBeforeOldMoveCommit = (key) async {
          if (key != 'k' || committed.isCompleted) return;
          committed.complete();
          await leave.future;
        };
        final first = IndexedDbBackend(databaseName: name);
        final second = IndexedDbBackend(databaseName: name);
        try {
          expect(await first.exists('__probe__'), isFalse);
          await committed.future.boundedStep(_bound, 'the drain holds k');
          final oldEtag = 't${DateTime.utc(2024, 5, 6).millisecondsSinceEpoch}';
          final change = first
              .replaceMetadata(
                'k',
                contentType: 'text/changed',
                ifMatch: variant == 'overwrittenWithEtag' ? oldEtag : null,
              )
              .then<({Object? value, Object? error})>(
                (_) => (value: 'ok', error: null),
                onError: (Object error) => (value: null, error: error),
              );
          await _untilQueued(generationLockName(name, 'v1:0:k'));
          if (variant == 'deleted') {
            await second.delete('k');
          } else {
            await second.write('k', _bytesOf('NEW'));
          }
          leave.complete();
          final outcome = await change;
          if (variant == 'deleted') {
            expect(outcome.error, isA<ObjectNotFoundError>());
          } else if (variant == 'overwritten') {
            expect(outcome.error, isNull);
            expect(await first.read('k'), _bytesOf('NEW'));
            expect((await first.head('k'))!.contentType, 'text/changed');
          } else {
            expect(outcome.error, isA<PreconditionFailedError>());
            expect(await first.read('k'), _bytesOf('NEW'));
          }
        } finally {
          if (!leave.isCompleted) leave.complete();
          debugBeforeOldMoveCommit = null;
          await second.dispose();
          await first.dispose();
        }
      }, timeout: t(40));
    }
  });

  test('without a lock manager a change waits for the read that holds the '
      'object, then answers ok', () async {
    final name = _name('no_locks_wait');
    await makeOldStore(name);
    await _plantChunked(name, 'k', _bytesOf('old bytes of k'));
    final drainStarted = Completer<void>();
    final drainGo = Completer<void>();
    debugBeforeDrain = () async {
      if (drainStarted.isCompleted) return;
      drainStarted.complete();
      await drainGo.future;
    };
    final readHolds = Completer<void>();
    final readGo = Completer<void>();
    debugOldLeaseHeld = (key) async {
      if (key != 'k' || readHolds.isCompleted) return;
      readHolds.complete();
      await readGo.future;
    };
    final waiting = Completer<void>();
    debugInPageWait = (String lease) async {
      if (lease != 'v1:0:k' || waiting.isCompleted) return;
      waiting.complete();
    };
    _shadowLocks();
    final backend = IndexedDbBackend(databaseName: name);
    try {
      expect(await backend.exists('__probe__'), isFalse);
      await drainStarted.future.boundedStep(_bound, 'the drain starts');
      final reading = backend.read('k');
      await readHolds.future.boundedStep(_bound, 'the read holds the lease');
      drainGo.complete();
      final changing = backend.replaceMetadata(
        'k',
        contentType: 'text/changed',
      );
      await waiting.future.boundedStep(
        _bound,
        'the change waits for the lease',
      );
      readGo.complete();
      expect(await reading, _bytesOf('old bytes of k'));
      await changing;
      expect((await backend.head('k'))!.contentType, 'text/changed');
      expect(await backend.read('k'), _bytesOf('old bytes of k'));
    } finally {
      if (!readGo.isCompleted) readGo.complete();
      if (!drainGo.isCompleted) drainGo.complete();
      _restoreLocks();
      await backend.dispose();
    }
  }, timeout: t(40));
  runListingAcrossLayoutsBattery();
}

/// Every key a listing returns, once, in key order, and the total of the
/// listed sizes. A listing reads what the stores hold, never a cache.
Future<List<String>> _listedKeys(
  IndexedDbBackend backend,
  String prefix,
) async {
  final keys = <String>[];
  String? cursor;
  do {
    final page = await backend.listPage(prefix, cursor: cursor, limit: 1);
    keys.addAll([for (final entry in page.entries) entry.key]);
    cursor = page.cursor;
  } while (cursor != null);
  return keys;
}

Future<int> _listedTotal(IndexedDbBackend backend) async {
  var total = 0;
  await for (final entry in backend.walk('')) {
    total += entry.storedBytes;
  }
  return total;
}

/// The listing across the old layout and the current one: each object is
/// listed once, whatever moves between two pages, two reads or two calls.
void runListingAcrossLayoutsBattery() {
  group('a listing across the old layout and the current one', () {
    test(
      'a page after the first meets an object moved between two pages',
      () async {
        final name = _name('list_between_pages');
        await makeOldStore(name);
        for (final key in ['a', 'b', 'c']) {
          await _plantChunked(name, key, _bytesOf(key));
        }
        final drainGo = Completer<void>();
        debugBeforeDrain = () => drainGo.future;
        final backend = IndexedDbBackend(databaseName: name);
        try {
          expect(await backend.exists('__probe__'), isFalse);
          final first = await backend.listPage('', limit: 1);
          final second = await backend.listPage(
            '',
            cursor: first.cursor,
            limit: 1,
          );
          await backend.replaceMetadata('c', contentType: 'text/moved');
          final third = await backend.listPage(
            '',
            cursor: second.cursor,
            limit: 1,
          );
          expect(
            [
              for (final page in [first, second, third])
                for (final entry in page.entries) entry.key,
            ],
            ['a', 'b', 'c'],
          );
        } finally {
          if (!drainGo.isCompleted) drainGo.complete();
          debugBeforeDrain = null;
          await backend.dispose();
        }
      },
      timeout: t(40),
    );

    test(
      'a move held after its commit is listed once, again and again',
      () async {
        final name = _name('list_held_move');
        await makeOldStore(name);
        await _plantChunked(name, 'j', _bytesOf('j bytes'));
        await _plantChunked(name, 'k', _bytesOf('k bytes'));
        final committed = Completer<void>();
        final leave = Completer<void>();
        debugAfterOldMoveCommit = (key) async {
          if (key != 'k' || committed.isCompleted) return;
          committed.complete();
          await leave.future;
        };
        final backend = IndexedDbBackend(databaseName: name);
        try {
          expect(await backend.exists('__probe__'), isFalse);
          final moving = backend.replaceMetadata('k', contentType: 'text/held');
          await committed.future.boundedStep(_bound, 'the move of k commits');
          for (var round = 0; round < 3; round++) {
            expect(await _listedKeys(backend, ''), [
              'j',
              'k',
            ], reason: 'round $round');
          }
          leave.complete();
          await moving;
        } finally {
          if (!leave.isCompleted) leave.complete();
          debugAfterOldMoveCommit = null;
          await backend.dispose();
        }
      },
      timeout: t(40),
    );

    test(
      'pages of limit 1 meet every key once while the drain moves them',
      () async {
        for (var round = 0; round < 4; round++) {
          final name = _name('list_drain_round');
          await makeOldStore(name);
          final keys = [
            for (var i = 0; i < 12; i++) 'k${i.toString().padLeft(2, '0')}',
          ];
          for (final key in keys) {
            await _plantChunked(name, key, _bytesOf(key));
          }
          await plantCurrentObject(name, key: 'z', bytes: _bytesOf('z'));
          final backend = IndexedDbBackend(databaseName: name);
          try {
            expect(await backend.exists('__probe__'), isFalse);
            final listed = await _listedKeys(backend, '');
            expect(listed, [...keys, 'z']..sort(), reason: 'round $round');
            await indexedDbBackendSettled(backend);
          } finally {
            await backend.dispose();
          }
        }
      },
      timeout: t(60),
    );

    test('a listing whose transaction aborts raises one error and nothing in '
        'the zone', () async {
      final name = _name('list_abort');
      await makeOldStore(name);
      await _plantChunked(name, 'a', _bytesOf('a'));
      await _plantChunked(name, 'b', _bytesOf('b'));
      final drainGo = Completer<void>();
      debugBeforeDrain = () => drainGo.future;
      final backend = IndexedDbBackend(databaseName: name);
      final zoneErrors = <Object>[];
      Object? caught;
      try {
        expect(await backend.exists('__probe__'), isFalse);
        await runZonedGuarded(() async {
          _abortAfter('openKeyCursor');
          try {
            await backend.listPage('', limit: 1);
          } catch (error) {
            caught = error;
          } finally {
            _restorePatches();
          }
        }, (error, stack) => zoneErrors.add(error));
        // The aborted transaction's request events are delivered before a
        // later transaction on the same database completes: that read is the
        // point after which a late error of the listing has reached the zone.
        expect(await backend.exists('after_abort'), isFalse);
        await Future<void>.value();
        expect(caught, isA<ReadError>());
        expect(zoneErrors, isEmpty);
      } finally {
        _restorePatches();
        if (!drainGo.isCompleted) drainGo.complete();
        debugBeforeDrain = null;
        await backend.dispose();
      }
    }, timeout: t(60));

    test('a clear between two pages ends the walk without an error', () async {
      final name = _name('list_clear_between');
      await makeOldStore(name);
      await _plantChunked(name, 'a', _bytesOf('a'));
      await _plantChunked(name, 'b', _bytesOf('b'));
      final drainGo = Completer<void>();
      debugBeforeDrain = () => drainGo.future;
      final backend = IndexedDbBackend(databaseName: name);
      try {
        expect(await backend.exists('__probe__'), isFalse);
        final first = await backend.listPage('', limit: 1);
        expect([for (final entry in first.entries) entry.key], ['a']);
        await backend.capabilities.clearer!.clear();
        final rest = await backend.listPage('', cursor: first.cursor, limit: 1);
        expect(rest.entries, isEmpty);
        expect(rest.cursor, isNull);
      } finally {
        if (!drainGo.isCompleted) drainGo.complete();
        debugBeforeDrain = null;
        await backend.dispose();
      }
    }, timeout: t(40));

    test(
      'a key with a U+FFFF unit after its prefix is under the prefix',
      () async {
        final name = _name('list_uffff');
        await ensureStoreSchema(name);
        final keys = ['a', 'ab', 'a\uffffb', 'b'];
        final backend = IndexedDbBackend(databaseName: name);
        try {
          for (final key in keys) {
            await backend.write(key, _bytesOf(key));
          }
          expect(await _listedKeys(backend, 'a'), ['a', 'ab', 'a\uffffb']);
          expect(await _listedKeys(backend, ''), ['a', 'ab', 'a\uffffb', 'b']);
          await backend.deletePrefix('a');
          expect(await _listedKeys(backend, ''), ['b']);
        } finally {
          await backend.dispose();
        }
      },
      timeout: t(40),
    );

    test('the reported total is the listing after each change, held and after '
        'the drain', () async {
      final name = _name('list_accounting');
      await makeOldStore(name);
      for (final key in ['o1', 'o2']) {
        await _plantChunked(name, key, _bytesOf('old $key'));
      }
      final drainGo = Completer<void>();
      debugBeforeDrain = () => drainGo.future;
      final backend = IndexedDbBackend(databaseName: name);
      final reporter = backend.capabilities.storedBytes!;
      var total = 0;
      final stop = reporter.listen((report) {
        switch (report) {
          case StoredBytesChanged():
            total += report.after - report.before;
          case StoredBytesUnknown():
            total = -1;
          case StoredBytesChanging():
            break;
        }
      });
      Future<void> agree(String step) async {
        if (total == -1) total = await _listedTotal(backend);
        expect(total, await _listedTotal(backend), reason: step);
      }

      try {
        expect(await backend.exists('__probe__'), isFalse);
        total = await _listedTotal(backend);
        await backend.write('c1', _bytesOf('current bytes'));
        await agree('write of a current key');
        await backend.write('o1', _bytesOf('a new body of o1'));
        await agree('write over an old object');
        await backend.copy('c1', 'o2');
        await agree('copy over an old object');
        await backend.writeStream(
          'o2',
          Stream.value(_bytesOf('streamed over o2')),
        );
        await agree('stream over an old object');
        await backend.capabilities.mover!.move('c1', 'm1');
        await agree('move of a current object');
        await backend.delete('o2');
        await agree('delete of an old object');
        await backend.deletePrefix('m');
        await agree('deletePrefix');
        drainGo.complete();
        await indexedDbBackendSettled(backend);
        await agree('after the drain');
        await backend.write('o1', _bytesOf('after the drain'));
        await agree('write after the drain');
      } finally {
        stop();
        if (!drainGo.isCompleted) drainGo.complete();
        debugBeforeDrain = null;
        await backend.dispose();
      }
    }, timeout: t(60));
  });
  runDeleteAcrossLayoutsBattery();
}

/// A delete whose lookup saw an old object, while a move of that object
/// commits, still removes it: the delete decides in its own transaction.
void runDeleteAcrossLayoutsBattery() {
  group('a delete across the old layout and the current one', () {
    for (final variant in ['plain', 'ifMatch', 'second instance']) {
      test(
        '$variant: a move that commits after the delete looked is removed',
        () async {
          final name = _name('delete_race_$variant');
          await makeOldStore(name);
          await _plantChunked(name, 'k', _bytesOf('old bytes of k'));
          final drainGo = Completer<void>();
          debugBeforeDrain = () => drainGo.future;
          final first = IndexedDbBackend(databaseName: name);
          final second = IndexedDbBackend(databaseName: name);
          final paused = Completer<void>();
          final resume = Completer<void>();
          debugAfterDeleteLookup = (key) async {
            if (key != 'k' || paused.isCompleted) return;
            paused.complete();
            await resume.future;
          };
          try {
            expect(await first.exists('__probe__'), isFalse);
            expect(await second.exists('__probe__'), isFalse);
            final etag = (await first.head('k'))!.etag;
            final deleting = first.delete(
              'k',
              ifMatch: variant == 'ifMatch' ? etag : null,
            );
            await paused.future.boundedStep(_bound, 'the delete looked at k');
            final mover = variant == 'second instance' ? second : first;
            final made = await mover.capabilities.materializer!.materialize(
              'k',
            );
            await made.dispose();
            resume.complete();
            await deleting;
            expect(await first.exists('k'), isFalse);
            expect(await second.exists('k'), isFalse);
            expect(await _listedKeys(first, ''), isEmpty);
          } finally {
            if (!resume.isCompleted) resume.complete();
            if (!drainGo.isCompleted) drainGo.complete();
            debugAfterDeleteLookup = null;
            debugBeforeDrain = null;
            await first.dispose();
            await second.dispose();
          }
        },
        timeout: t(60),
      );
    }

    for (final seed in [1, 2, 3, 4, 5, 6]) {
      test('a seeded random run over two instances and a drain matches the '
          'acknowledged changes (seed $seed)', () async {
        await _randomRun(seed);
      }, timeout: t(60));
    }
  });
}

/// A seeded run of changes over two instances of one store while the drain
/// runs. Each change is acknowledged before the next; every listing and read
/// must agree with the model of the acknowledged changes. A delete is raced
/// with a move of its key from the other instance, at random.
Future<void> _randomRun(int seed) async {
  final rng = Random(seed);
  final name = _name('delete_random_$seed');
  await makeOldStore(name);
  const keys = ['k0', 'k1', 'k2', 'k3', 'k4'];
  final model = <String, Uint8List>{};
  for (final key in keys.take(3)) {
    await _plantChunked(name, key, _bytesOf('old $key'));
    model[key] = _bytesOf('old $key');
  }
  // The drain is held for the first half of the run, so the objects stay old
  // long enough to be raced, and runs for the second half.
  final drainGo = Completer<void>();
  debugBeforeDrain = () => drainGo.future;
  final first = IndexedDbBackend(databaseName: name);
  final second = IndexedDbBackend(databaseName: name);
  final backends = [first, second];
  try {
    expect(await first.exists('__probe__'), isFalse);
    expect(await second.exists('__probe__'), isFalse);
    for (var step = 0; step < 30; step++) {
      if (step == 15) drainGo.complete();
      final x = backends[rng.nextInt(2)];
      final y = backends[rng.nextInt(2)];
      final key = keys[rng.nextInt(keys.length)];
      final to = keys[rng.nextInt(keys.length)];
      final why = 'seed $seed step $step';
      switch (rng.nextInt(6)) {
        case 0:
          final bytes = _bytesOf('v$step');
          await x.write(key, bytes);
          model[key] = bytes;
        case 1:
          var raced = false;
          final present = model.containsKey(key);
          debugAfterDeleteLookup = (k) async {
            if (k != key || raced || !present || rng.nextBool()) return;
            raced = true;
            final made = await y.capabilities.materializer!.materialize(key);
            await made.dispose();
          };
          try {
            await x.delete(key);
          } finally {
            debugAfterDeleteLookup = null;
          }
          model.remove(key);
        case 2:
          if (model.containsKey(key)) {
            await x.copy(key, to);
            model[to] = model[key]!;
          } else {
            await expectLater(
              x.copy(key, to),
              throwsA(isA<ObjectNotFoundError>()),
              reason: why,
            );
          }
        case 3:
          if (key == to) break;
          if (model.containsKey(key)) {
            await x.capabilities.mover!.move(key, to);
            model[to] = model[key]!;
            model.remove(key);
          } else {
            await expectLater(
              x.capabilities.mover!.move(key, to),
              throwsA(isA<ObjectNotFoundError>()),
              reason: why,
            );
          }
        case 4:
          if (model.containsKey(key)) {
            await x.replaceMetadata(key, contentType: 'text/$step');
          } else {
            await expectLater(
              x.replaceMetadata(key, contentType: 'text/$step'),
              throwsA(isA<ObjectNotFoundError>()),
              reason: why,
            );
          }
        case 5:
          if (model.containsKey(key)) {
            final made = await y.capabilities.materializer!.materialize(key);
            await made.dispose();
          }
      }
      final listed = [for (final e in await x.list('')) e.key]..sort();
      expect(listed, model.keys.toList()..sort(), reason: why);
      for (final entry in model.entries) {
        expect(
          await y.read(entry.key),
          entry.value,
          reason: '$why ${entry.key}',
        );
      }
    }
  } finally {
    if (!drainGo.isCompleted) drainGo.complete();
    debugBeforeDrain = null;
    await first.dispose();
    await second.dispose();
  }
}

/// Waits until a Web Lock request for [name] is queued behind its holder.
Future<void> _untilQueued(String name) async {
  final locks = globalLockManager()!;
  var waiting = true;
  Future<void> look() async {
    while (waiting) {
      final snapshot = await locks.query().toDart;
      if (snapshot.pending.toDart.any((info) => info.name == name)) return;
      await eventLoopTurn();
    }
  }

  try {
    await look().boundedStep(_bound, 'a request is queued for $name');
  } finally {
    waiting = false;
  }
}

/// Makes `navigator.locks` undefined with an own property, as a page that is
/// not a secure context has it.
void _shadowLocks() {
  final descriptor = JSObject()
    ..setProperty('value'.toJS, globalContext.getProperty('undefined'.toJS))
    ..setProperty('configurable'.toJS, true.toJS);
  globalContext.getProperty<JSObject>('Object'.toJS).callMethodVarArgs(
    'defineProperty'.toJS,
    [_navigatorObject, 'locks'.toJS, descriptor],
  );
}

/// Removes the shadow over `navigator.locks`.
void _restoreLocks() {
  globalContext.getProperty<JSObject>('Reflect'.toJS).callMethodVarArgs(
    'deleteProperty'.toJS,
    [_navigatorObject, 'locks'.toJS],
  );
}

JSObject get _navigatorObject =>
    globalContext.getProperty<JSObject>('navigator'.toJS);

Uint8List _bytesOf(String text) => Uint8List.fromList(utf8.encode(text));

/// The answer of a call as the contract names it: `ok`, or the error's name.
Future<String> _answerOf(Future<void> Function() call) async {
  try {
    await call();
    return 'ok';
  } catch (error) {
    return 'error ${error.runtimeType}';
  }
}

/// Holds the shared lock of each plain 1.0.0 object in [keys], so the drain
/// skips them.
Future<List<Future<void> Function()>> _holdLeases(
  String databaseName,
  List<String> keys,
) async {
  final locks = globalLockManager()!;
  final releases = <Future<void> Function()>[];
  for (final key in keys) {
    final release = await holdLock(
      locks,
      generationLockName(databaseName, 'v1:0:$key'),
      shared: true,
    );
    releases.add(release!);
  }
  return releases;
}

/// Loads a pair `a/b` and `a/b/c` as 1.0.0 left it, then runs the same calls
/// with the drain held ([drained] false) or after it; answers each call and
/// the final bytes.
Future<List<String>> _runPair(String name, {required bool drained}) async {
  await makeOldStore(name);
  await plantPlainOldRecord(name, 'a/b', _bytesOf('old parent'));
  await plantPlainOldRecord(name, 'a/b/c', _bytesOf('old child'));
  final releases = drained
      ? <Future<void> Function()>[]
      : await _holdLeases(name, ['a/b', 'a/b/c']);
  final backend = IndexedDbBackend(databaseName: name);
  final answers = <String>[];
  try {
    expect(await backend.exists('__probe__'), isFalse);
    if (drained) await waitForOldStoreDrained(name, backend);
    await backend.write('s', _bytesOf('source s'));
    await backend.write('t', _bytesOf('source t'));
    for (final key in ['a/b', 'a/b/c']) {
      answers.add(await _answerOf(() => backend.write(key, _bytesOf('write'))));
      answers.add(
        await _answerOf(
          () => backend.writeStream(
            key,
            Stream<List<int>>.value(_bytesOf('stream')),
          ),
        ),
      );
      answers.add(await _answerOf(() => backend.copy('s', key)));
      answers.add(
        await _answerOf(() => backend.capabilities.mover!.move('t', key)),
      );
      await backend.write('t', _bytesOf('source t'));
    }
    const fresh = 'a/b/d';
    answers.add(await _answerOf(() => backend.write(fresh, _bytesOf('new'))));
    answers.add(await _answerOf(() => backend.copy('s', fresh)));
    answers.add(
      await _answerOf(() => backend.capabilities.mover!.move('t', fresh)),
    );
    for (final release in releases) {
      await release();
    }
    await waitForOldStoreDrained(name, backend);
    answers.add('a/b: ${utf8.decode(await backend.read('a/b'))}');
    answers.add('a/b/c: ${utf8.decode(await backend.read('a/b/c'))}');
    return answers;
  } finally {
    await backend.dispose();
  }
}

/// Reads `k`, a plain 1.0.0 object, while the read waits between its choice
/// of the old record and its lease, and runs [variant] meanwhile: the object
/// is moved by a replace of its metadata, overwritten, or deleted. Answers
/// the read's value or error.
Future<({Object? value, Object? error})> _opAcrossChange(
  String name,
  Future<Object?> Function(IndexedDbBackend backend) op,
  String variant,
) async {
  await makeOldStore(name);
  await _plantChunked(name, 'k', _bytesOf('old bytes of k'));
  final hold = await _holdLeases(name, ['k']);
  final backend = IndexedDbBackend(databaseName: name);
  final paused = Completer<void>();
  final resume = Completer<void>();
  debugBeforeOldLease = (key) async {
    if (key != 'k' || paused.isCompleted) return;
    paused.complete();
    await resume.future;
  };
  try {
    expect(await backend.exists('__probe__'), isFalse);
    await indexedDbBackendSettled(backend);
    final pending = op(backend).then<({Object? value, Object? error})>(
      (value) => (value: value, error: null),
      onError: (Object error) => (value: null, error: error),
    );
    await paused.future.boundedStep(_bound, 'the read holds its old record');
    for (final release in hold) {
      await release();
    }
    if (variant == 'moved') {
      await _moveWhileRead(backend, resume);
    } else if (variant == 'deleted') {
      await backend.delete('k');
      resume.complete();
    } else {
      await backend.write('k', _bytesOf('NEW'));
      resume.complete();
    }
    return await pending;
  } finally {
    debugBeforeOldLease = null;
    debugAfterOldMoveCommit = null;
    await backend.dispose();
  }
}

/// Moves `k` by a replace of its metadata, and lets the read go on once the
/// move has committed and before the move releases the old lease.
Future<void> _moveWhileRead(
  IndexedDbBackend backend,
  Completer<void> resume,
) async {
  final committed = Completer<void>();
  final leaveCommit = Completer<void>();
  debugAfterOldMoveCommit = (key) async {
    if (key != 'k' || committed.isCompleted) return;
    committed.complete();
    await leaveCommit.future;
  };
  final moving = backend.replaceMetadata('k', contentType: 'text/plain');
  await committed.future.boundedStep(_bound, 'the move commits');
  resume.complete();
  leaveCommit.complete();
  await moving;
}

/// A 1.0.0 record with [body], [metadata] and [writtenAt], as the store holds.
JSObject _oldRecord(
  Uint8List body,
  Map<String, String> metadata,
  DateTime writtenAt,
) =>
    <String, Object?>{
          'body': body.toJS,
          'contentType': null,
          'metadata': metadata
              .map((key, value) => MapEntry(key, value.toJS))
              .jsify(),
          'writtenAt': writtenAt.millisecondsSinceEpoch.toJS,
        }.jsify()
        as JSObject;

/// Plants the chunked 1.0.0 object [key] of [bytes]: a manifest that names one
/// chunk row, as 1.0.0 wrote it.
Future<void> _plantChunked(String name, String key, Uint8List bytes) async {
  final writtenAt = DateTime.utc(2024, 5, 6);
  await rawPut(
    name,
    'files',
    '${key}__g0__c0'.toJS,
    _oldRecord(bytes, const {}, writtenAt),
  );
  await rawPut(
    name,
    'files',
    '${key}__manifest'.toJS,
    _oldRecord(Uint8List(0), {
      'generation': '0',
      'chunkCount': '1',
      'totalSize': '${bytes.length}',
    }, writtenAt),
  );
}

final class _NeverOldTx implements OldTx {
  @override
  web.IDBObjectStore store(String name) =>
      throw StateError('the base transaction was reached for $name');

  @override
  void put(String store, JSAny? value, JSAny key) =>
      throw StateError('the base transaction was reached for put $store');

  @override
  void delete(String store, JSAny key) =>
      throw StateError('the base transaction was reached for delete $store');

  @override
  void deletePrefix(String store, String prefix, web.IDBKeyRange range) =>
      throw StateError('the base transaction was reached for deletePrefix');

  @override
  void clear(String store) =>
      throw StateError('the base transaction was reached for clear $store');

  @override
  void deleteAt(String store, web.IDBCursorWithValue cursor) =>
      throw StateError('the base transaction was reached for deleteAt $store');

  @override
  void read(web.IDBRequest request, void Function(JSAny? value) then) {}

  @override
  void fail(Object error) {}
}

/// A test reader whose one space is `files` but which asks OldTx for the
/// current `objects` store.
final class _CrossSpaceReader implements OldObjectReader {
  const _CrossSpaceReader();

  @override
  int get format => 99;

  @override
  List<String> get spaces => const ['files'];

  @override
  Future<bool> holdsAny(web.IDBDatabase db) async => false;

  @override
  void findIn(OldTx tx, String key, void Function(OldObject? object) then) {
    tx.store(indexedDbObjectsStore);
    then(null);
  }

  @override
  void scanIn(
    OldTx tx,
    String prefix, {
    String? after,
    required int limit,
    required void Function(List<OldObject> objects) then,
  }) {
    tx.store(indexedDbObjectsStore);
    then(const []);
  }

  @override
  void probeIn(OldTx tx, String key, void Function(OldObject? object) then) {
    tx.store(indexedDbObjectsStore);
    then(null);
  }

  @override
  void firstUnderIn(OldTx tx, String prefix, void Function(String? key) then) {
    tx.store(indexedDbObjectsStore);
    then(null);
  }

  @override
  Future<({List<OldObject> objects, String? next})> listUnder(
    web.IDBDatabase db,
    String prefix, {
    String? after,
    required int limit,
  }) async => (objects: const <OldObject>[], next: null);

  @override
  Stream<Uint8List> body(
    web.IDBDatabase db,
    OldObject object, {
    int start = 0,
    int? end,
  }) async* {}

  @override
  Future<bool> holdsUncounted(web.IDBDatabase db, OldObject object) async =>
      false;

  @override
  Future<int> rangeSizeOf(web.IDBDatabase db, OldObject object) async =>
      object.size;

  @override
  void removeIn(OldTx tx, OldObject object, void Function(bool removed) then) {
    tx.store(indexedDbObjectsStore);
    then(false);
  }

  @override
  void reclaim(OldTx tx, OldObject object) {}

  @override
  void reapIn(OldTx tx, String key) {}

  @override
  void removeUnderIn(OldTx tx, String prefix) {}

  @override
  void reapNamedIn(OldTx tx, String key) {}

  @override
  Future<OldObject?> removedAt(web.IDBDatabase db, String key) async => null;

  @override
  Future<List<OldObject>> removedUnder(
    web.IDBDatabase db,
    String prefix,
  ) async => const [];

  @override
  Future<List<String>> unknownKeys(web.IDBDatabase db) async => const [];
}

Future<web.IDBDatabase> _openDb(String name) async {
  final opened = Completer<web.IDBDatabase>();
  final request = web.window.indexedDB.open(name);
  request.onsuccess = ((web.Event _) {
    if (!opened.isCompleted) opened.complete(request.result as web.IDBDatabase);
  }).toJS;
  request.onerror = ((web.Event _) {
    if (!opened.isCompleted) opened.completeError(StateError('open $name'));
  }).toJS;
  return opened.future;
}

final class _NullLockHost implements OldObjectsHost {
  _NullLockHost(this.db);

  final web.IDBDatabase db;
  int writes = 0;

  @override
  Future<bool> mayDrain() async => true;

  Future<void> dispose() async {}

  Never _write() {
    writes++;
    throw StateError('a collision must write nothing');
  }

  @override
  Future<web.IDBDatabase> rungDatabase(String key) async => db;

  @override
  Future<T> rungWrite<T>(
    List<String> stores,
    String key,
    T Function(OldTx tx) body, {
    bool counts = false,
  }) async => _write();

  @override
  Future<int> noteConnection(String key) async => _write();

  @override
  void partsKept(
    OldTx tx,
    String key,
    String generation,
    int partCount,
    int noted,
    void Function() proceed,
  ) => _write();

  @override
  String newToken() => '0123456789abcdef';

  @override
  int get partSize => 4 * 1024 * 1024;

  @override
  bool get keepsChecksums => false;

  @override
  Future<Future<void> Function()?> lockGeneration(String token) async => null;

  @override
  Future<Future<void> Function()?> takeExclusive(
    String lease, {
    required bool wait,
  }) async => () async {};

  @override
  Future<Future<void> Function()> holdShared(String lease) async => () async {};

  @override
  Future<void> putPart(
    String key,
    String token,
    int index,
    List<Uint8List> pieces,
    int size,
  ) async => _write();

  @override
  Future<({int size, int crc})> readParts(
    String key,
    String token,
    int partCount,
    void Function(int length) onPart,
  ) async => _write();

  @override
  Future<void> sweepGeneration(String key, String generation) async => _write();

  @override
  JSObject currentRecord({
    required int size,
    required String? contentType,
    required Map<String, String> metadata,
    required DateTime writtenAt,
    required DateTime? agedFrom,
    required String generation,
    required int partCount,
    required String? crc32,
    required String? rev,
  }) => _write();

  @override
  void notice(String message) {}
}
