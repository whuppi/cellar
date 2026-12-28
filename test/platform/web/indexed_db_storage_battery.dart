/// The web object store of cellar 2.0.0 in a real browser: one database per
/// bucket with an `objects` record store and a `parts` store of Blob parts,
/// the crash-safe write of one part per transaction, the generation lease and
/// the sweep, a delete on a full store, and the row-8 survival matrix.
/// Invoked ONLY by the web suite.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:math' show max, min;
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/src/backends/indexed_db/format/indexed_db_names.dart'
    show indexedDbFormatKey, indexedDbReservedStore;
import 'package:cellar/src/backends/indexed_db/format/indexed_db_schema.dart'
    show databaseVersionOf, indexedDbSchemaVersion;
import 'package:cellar/src/backends/indexed_db/indexed_db_backend_web.dart'
    show indexedDbBackendSettled;
import 'package:cellar/src/backends/indexed_db/format/indexed_db_sizes.dart'
    show bodyPartSize;
import 'package:cellar/src/backends/indexed_db/store/part_body.dart'
    show inlinePartLimit;
import 'package:cellar/src/format/specs.dart' show formatSpecs;
import 'package:cellar/src/format/specs/indexed_db/format_2_0.dart'
    show indexedDbFormat2_0;
import 'package:cellar/src/rules/key_validation.dart' show isStateKey;
import 'package:test/test.dart';
import 'package:web/web.dart' as web;

import '../../harness/bytes_by.dart';
import '../../harness/test_encryption.dart';
import '../../harness/timeouts.dart';
import 'indexed_db_helpers.dart';

const int _mib = 1024 * 1024;

/// The fixed part size of the measured design: 4 MiB.
const int _partSize = 4 * _mib;

var _databases = 0;
final _knownDatabases = <String>{};

String _name(String label) {
  final name = 'cellar_parts_${label}_${_databases++}';
  _knownDatabases.add(name);
  return name;
}

Uint8List _bytes(int length, [int salt = 1]) =>
    bytesBy(length, (i) => (i * 7 + salt) % 251);

// ── Reading the browser's stores directly ─────────────────────────────

Future<T> _withDb<T>(
  String name,
  Future<T> Function(web.IDBDatabase db) body,
) async {
  final opened = Completer<web.IDBDatabase>();
  final request = web.window.indexedDB.open(name);
  request.onsuccess = ((web.Event _) {
    if (!opened.isCompleted) opened.complete(request.result as web.IDBDatabase);
  }).toJS;
  request.onerror = ((web.Event _) {
    if (!opened.isCompleted) opened.completeError(StateError('open $name'));
  }).toJS;
  final db = await opened.future;
  try {
    return await body(db);
  } finally {
    db.close();
  }
}

Future<JSAny?> _result(web.IDBRequest request) {
  final done = Completer<JSAny?>();
  request.onsuccess = ((web.Event _) {
    if (!done.isCompleted) done.complete(request.result);
  }).toJS;
  request.onerror = ((web.Event _) {
    if (!done.isCompleted) done.completeError(StateError('request failed'));
  }).toJS;
  return done.future;
}

Future<List<String>> _storeNames(String name) => _withDb(name, (db) async {
  final names = db.objectStoreNames;
  return [for (var i = 0; i < names.length; i++) names.item(i)!];
});

/// The database names the browser lists for this origin.
Future<List<String>> _databaseNames() async {
  final names = <String>[];
  for (final name in _knownDatabases) {
    final opened = Completer<bool>();
    final request = web.window.indexedDB.open(name);
    var missing = false;
    request.onupgradeneeded = ((web.Event event) {
      if (request.result != null && request.transaction != null) {
        missing = true;
        request.transaction!.abort();
      }
    }).toJS;
    request.onsuccess = ((web.Event event) {
      (request.result as web.IDBDatabase).close();
      if (!opened.isCompleted) opened.complete(!missing);
    }).toJS;
    request.onerror = ((web.Event event) {
      if (!opened.isCompleted) opened.complete(!missing);
    }).toJS;
    if (await opened.future) names.add(name);
  }
  return names;
}

/// Plants a database [name] at [version] with one row in a `future` store,
/// as a later build's layout would leave it.
Future<void> _plantNewerDatabase(String name, int version) async {
  final opened = Completer<web.IDBDatabase>();
  final request = web.window.indexedDB.open(name, version);
  request.onupgradeneeded = ((web.Event _) {
    (request.result as web.IDBDatabase).createObjectStore('future');
  }).toJS;
  request.onsuccess = ((web.Event _) {
    if (!opened.isCompleted) opened.complete(request.result as web.IDBDatabase);
  }).toJS;
  request.onerror = ((web.Event _) {
    if (!opened.isCompleted) opened.completeError(StateError('open $name'));
  }).toJS;
  final db = await opened.future;
  final tx = db.transaction('future'.toJS, 'readwrite');
  final done = Completer<void>();
  tx.oncomplete = ((web.Event _) {
    if (!done.isCompleted) done.complete();
  }).toJS;
  tx.onerror = ((web.Event _) {
    if (!done.isCompleted) done.completeError(StateError('plant $name'));
  }).toJS;
  tx.objectStore('future').put('marker'.toJS, 'row'.toJS);
  await done.future;
  db.close();
}

Future<List<String>> _objectKeys(String name) => _withDb(name, (db) async {
  final keys = await _result(
    db
        .transaction('objects'.toJS, 'readonly')
        .objectStore('objects')
        .getAllKeys(),
  );
  return [
    for (final key in (keys! as JSArray<JSAny?>).toDart)
      (key! as JSString).toDart,
  ];
});

Future<Map<String, Object?>?> _recordOf(String name, String key) =>
    _withDb(name, (db) async {
      final value = await _result(
        db
            .transaction('objects'.toJS, 'readonly')
            .objectStore('objects')
            .get(key.toJS),
      );
      if (value == null) return null;
      return (value.dartify()! as Map).cast<String, Object?>();
    });

/// Every part row of [name] as `[key, generation, index]`, in key order.
Future<List<List<Object?>>> _partRows(String name) => _withDb(name, (db) async {
  final keys = await _result(
    db.transaction('parts'.toJS, 'readonly').objectStore('parts').getAllKeys(),
  );
  return [
    for (final key in (keys! as JSArray<JSAny?>).toDart)
      (key!.dartify()! as List).cast<Object?>(),
  ];
});

Future<List<JSAny>> _partValues(String name) => _withDb(name, (db) async {
  final values = await _result(
    db.transaction('parts'.toJS, 'readonly').objectStore('parts').getAll(),
  );
  return [for (final value in (values! as JSArray<JSAny?>).toDart) value!];
});

Future<void> _putPartRow(
  String name,
  String key,
  String generation,
  int index,
  Uint8List bytes,
) => _withDb(name, (db) async {
  final tx = db.transaction('parts'.toJS, 'readwrite');
  final done = Completer<void>();
  tx.oncomplete = ((web.Event _) {
    if (!done.isCompleted) done.complete();
  }).toJS;
  tx.onerror = ((web.Event _) {
    if (!done.isCompleted) done.completeError(StateError('put part failed'));
  }).toJS;
  tx
      .objectStore('parts')
      .put(
        web.Blob([bytes.toJS].toJS),
        <JSAny>[key.toJS, generation.toJS, index.toJS].toJS,
      );
  await done.future;
});

Future<Uint8List> _fetchUrl(String url) async {
  final response = await web.window.fetch(url.toJS).toDart;
  expect(response.status, 200);
  return (await response.arrayBuffer().toDart).toDart.asUint8List();
}

/// The held and pending Web Locks whose name starts with [prefix].
Future<List<({String name, String mode, bool held})>> _locks(
  String prefix,
) async {
  final snapshot = await web.window.navigator.locks.query().toDart;
  final out = <({String name, String mode, bool held})>[];
  for (final lock in snapshot.held.toDart) {
    if (lock.name.startsWith(prefix)) {
      out.add((name: lock.name, mode: lock.mode.toString(), held: true));
    }
  }
  for (final lock in snapshot.pending.toDart) {
    if (lock.name.startsWith(prefix)) {
      out.add((name: lock.name, mode: lock.mode.toString(), held: false));
    }
  }
  return out;
}

/// The lease id of the record at [key], read straight from the store.
Future<String> _leaseOf(String name, String key) async =>
    (await _recordOf(name, key))!['lease']! as String;

bool _sameBytes(Uint8List a, Uint8List b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

// ── Patching the browser's classes ─────────────────────────────────────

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

JSFunction _afterCall(
  JSFunction original,
  void Function(JSObject self, JSAny? result, JSObject args) hook,
) {
  final factory = globalContext
      .getProperty<JSFunction>('Function'.toJS)
      .callAsConstructor<JSFunction>(
        'original'.toJS,
        'hook'.toJS,
        'return function () {'
                ' var result = original.apply(this, arguments);'
                ' hook(this, result, arguments);'
                ' return result; };'
            .toJS,
      );
  return factory.callAsFunction(null, original, hook.toJS)! as JSFunction;
}

/// Makes `IDBObjectStore.put` throw a `DOMException` named [errorName] on
/// [onlyStore], and only when the key (the second argument) is not the empty
/// commits counter when [skipEmptyKey] is set.
void _throwOnPut(
  String errorName, {
  required String onlyStore,
  bool skipEmptyKey = false,
}) {
  final proto = _prototype('IDBObjectStore');
  final original = proto.getProperty<JSFunction>('put'.toJS);
  final factory = globalContext
      .getProperty<JSFunction>('Function'.toJS)
      .callAsConstructor<JSFunction>(
        'original'.toJS,
        'return function () {'
                ' if (this.name === "$onlyStore"'
                '     && !($skipEmptyKey && arguments[1] === "")) {'
                '   throw new DOMException("simulated full", "$errorName");'
                ' }'
                ' return original.apply(this, arguments); };'
            .toJS,
      );
  _patch(proto, 'put', factory.callAsFunction(null, original));
}

/// Makes the [nth] call (0-based) of `IDBObjectStore.put` on [onlyStore] fail
/// with [errorName].
void _throwOnNthPut(int nth, String errorName, {required String onlyStore}) {
  final proto = _prototype('IDBObjectStore');
  final original = proto.getProperty<JSFunction>('put'.toJS);
  final factory = globalContext
      .getProperty<JSFunction>('Function'.toJS)
      .callAsConstructor<JSFunction>(
        'original'.toJS,
        'return (function () {'
                ' var count = 0;'
                ' return function () {'
                '   if (this.name === "$onlyStore") {'
                '     if (count++ === $nth) {'
                '       throw new DOMException("simulated failure", "$errorName");'
                '     }'
                '   }'
                '   return original.apply(this, arguments); };'
                ' })()'
            .toJS,
      );
  _patch(proto, 'put', factory.callAsFunction(null, original));
}

/// One call to a method of an object store, with the store and the key.
typedef _StoreCall = ({String store, String? key});

List<_StoreCall> _recordStoreCalls(String method, {int keyIndex = 1}) {
  final calls = <_StoreCall>[];
  final proto = _prototype('IDBObjectStore');
  _patch(
    proto,
    method,
    _afterCall(proto.getProperty<JSFunction>(method.toJS), (
      JSObject self,
      JSAny? result,
      JSObject args,
    ) {
      final arg = args.getProperty<JSAny?>(keyIndex.toJS);
      calls.add((
        store: (self as web.IDBObjectStore).name,
        key: arg.isA<JSString>() ? (arg! as JSString).toDart : null,
      ));
    }),
  );
  return calls;
}

/// Every transaction opened from now on: its store names and its mode.
List<({List<String> stores, String mode})> _recordTransactions() {
  final opened = <({List<String> stores, String mode})>[];
  final proto = _prototype('IDBDatabase');
  _patch(
    proto,
    'transaction',
    _afterCall(proto.getProperty<JSFunction>('transaction'.toJS), (
      JSObject self,
      JSAny? result,
      JSObject args,
    ) {
      final storesArg = args.getProperty<JSAny?>(0.toJS);
      final stores = <String>[];
      if (storesArg.isA<JSArray>()) {
        for (final item in (storesArg! as JSArray<JSAny?>).toDart) {
          if (item.isA<JSString>()) stores.add((item! as JSString).toDart);
        }
      } else if (storesArg.isA<JSString>()) {
        stores.add((storesArg! as JSString).toDart);
      }
      final modeArg = args.getProperty<JSAny?>(1.toJS);
      opened.add((
        stores: stores,
        mode: modeArg.isA<JSString>()
            ? (modeArg! as JSString).toDart
            : 'readonly',
      ));
    }),
  );
  return opened;
}

/// Holds the exclusive Web Lock [lockName] until the returned function runs,
/// as another instance's writer or sweep does.
Future<Future<void> Function()> _holdExclusive(String lockName) async {
  final granted = Completer<Future<void> Function()>();
  final release = Completer<void>();
  late final Future<void> requested;
  final callback = ((JSAny? lock) {
    granted.complete(() {
      if (!release.isCompleted) release.complete();
      return requested;
    });
    return release.future.then<JSAny?>((_) => null).toJS;
  }).toJS;
  requested = web.window.navigator.locks
      .request(lockName, web.LockOptions(mode: 'exclusive'), callback)
      .toDart
      .then<void>((_) {});
  final letGo = await granted.future;
  return letGo;
}

Future<Future<void> Function()> _holdShared(String lockName) async {
  final granted = Completer<Future<void> Function()>();
  final release = Completer<void>();
  late final Future<void> requested;
  final callback = ((JSAny? lock) {
    granted.complete(() {
      if (!release.isCompleted) release.complete();
      return requested;
    });
    return release.future.then<JSAny?>((_) => null).toJS;
  }).toJS;
  requested = web.window.navigator.locks
      .request(lockName, web.LockOptions(mode: 'shared'), callback)
      .toDart
      .then<void>((_) {});
  final letGo = await granted.future;
  return letGo;
}

String _generationLock(String databaseName, String lease) =>
    'cellar-gen:$databaseName:$lease';

void runIndexedDbStorageBattery() {
  tearDown(_restorePatches);

  group('the objects and parts shape', () {
    test('a fresh database holds objects, parts, a reserved store and an '
        'empty files store', () async {
      final name = _name('shape');
      final backend = IndexedDbBackend(databaseName: name);
      addTearDown(backend.dispose);
      await backend.write('k', _bytes(10));

      final stores = await _storeNames(name);
      expect(stores, containsAll(['objects', 'parts', 'reserved', 'files']));
      expect(stores, hasLength(4));
      expect((await _objectKeys(name)).where((k) => k.isNotEmpty), ['k']);
      expect(
        await _withDb(name, (db) async {
          final keys = await _result(
            db
                .transaction('files'.toJS, 'readonly')
                .objectStore('files')
                .getAllKeys(),
          );
          return (keys! as JSArray<JSAny?>).toDart.length;
        }),
        0,
        reason: 'the old store holds no row on a store 2.0.0 created',
      );
    }, timeout: t(30));

    test('the objects record carries size, etag, metadata, agedFrom, '
        'generation, lease and part count', () async {
      final name = _name('record');
      final backend = IndexedDbBackend(databaseName: name);
      addTearDown(backend.dispose);
      final aged = DateTime.utc(2026, 1, 2, 3, 4, 5);
      await backend.write(
        'k',
        _bytes(10),
        WriteOptions(
          contentType: 'text/plain',
          metadata: const {'m': 'v'},
          agedFrom: aged,
        ),
      );

      final record = (await _recordOf(name, 'k'))!;
      expect(record.keys.toSet(), {
        'size',
        'rev',
        'contentType',
        'metadata',
        'writtenAt',
        'agedFrom',
        'generation',
        'lease',
        'partCount',
        'crc32',
      });
      expect(record['size'], 10);
      expect(record['rev'], matches(RegExp(r'^r[0-9a-f]{32}$')));
      expect(record['contentType'], 'text/plain');
      expect((record['metadata']! as Map)['m'], 'v');
      expect(record['writtenAt'], isA<num>());
      expect(record['agedFrom'], aged.microsecondsSinceEpoch);
      expect(record['generation'], isA<String>());
      expect(record['lease'], isA<String>());
      expect(record['partCount'], 1);

      final info = (await backend.head('k'))!;
      expect(info.etag, record['rev']);
      expect(info.size, 10);
      expect(info.contentType, 'text/plain');
      expect(info.metadata, {'m': 'v'});
      expect(info.agedFrom, aged);
    }, timeout: t(30));

    test('a small object is one part and a larger one is parts of 4 MiB: a '
        'small part is stored as bytes, a large one as a Blob', () async {
      final name = _name('parts');
      final backend = IndexedDbBackend(databaseName: name);
      addTearDown(backend.dispose);
      final small = _bytes(10);
      await backend.write('small', small);
      expect(await _partRows(name), hasLength(1));
      final smallPart = (await _partValues(name)).single;
      expect(smallPart.isA<JSUint8Array>(), isTrue);
      expect((smallPart as JSUint8Array).toDart, small);

      final large = _bytes(_partSize + 100);
      await backend.write('large', large);
      final rows = (await _partRows(name))
          .where((k) => k[0] == 'large')
          .toList();
      expect(rows, hasLength(2));
      final parts = await _partValues(name);
      expect((parts[0] as web.Blob).size, _partSize);
      expect((parts[1] as JSUint8Array).toDart, large.sublist(_partSize));
      expect(await backend.read('large'), large);
    }, timeout: t(30));

    test('a part of the most bytes that are kept in the row, and one of a byte '
        'more, read back whole, in ranges, as a stream and by a handle; the row '
        'keeps no byte of the buffer the caller gave a view of', () async {
      final name = _name('inline_limit');
      final backend = IndexedDbBackend(databaseName: name);
      addTearDown(backend.dispose);
      for (final size in [inlinePartLimit, inlinePartLimit + 1]) {
        final whole = _bytes(size + 5000);
        final body = Uint8List.sublistView(whole, 2000, 2000 + size);
        await backend.write(
          'k$size',
          body,
          const WriteOptions(contentType: 'a/b'),
        );
        await backend.copy('k$size', 'copy$size');
        await backend.capabilities.mover!.move('copy$size', 'moved$size');
        for (final key in ['k$size', 'moved$size']) {
          expect(await backend.read(key), body);
          expect(
            await backend.readRange(key, start: 7, length: 90),
            body.sublist(7, 97),
          );
          expect(
            await backend.readRange(key, start: size - 3, length: 90),
            body.sublist(size - 3),
          );
          final streamed = BytesBuilder();
          await backend.readStream(key).forEach(streamed.add);
          expect(streamed.takeBytes(), body);
          final handle = await backend.capabilities.materializer!.materialize(
            key,
          );
          expect(await _fetchUrl('${handle.uri}'), body);
          await handle.dispose();
        }
      }
      final parts = await _partValues(name);
      expect(parts, hasLength(4));
      for (final part in parts) {
        if (part.isA<web.Blob>()) {
          expect((part as web.Blob).size, inlinePartLimit + 1);
        } else {
          final bytes = (part as JSUint8Array).toDart;
          expect(bytes, hasLength(inlinePartLimit));
          expect(bytes.buffer.lengthInBytes, inlinePartLimit);
        }
      }
    }, timeout: t(30));

    test('the limits the code writes by are the ones the format states', () {
      final constants = indexedDbFormat2_0.constants;
      expect(bodyPartSize, constants['partSize']);
      expect(
        inlinePartLimit,
        lessThanOrEqualTo(constants['inlinePartCeiling']!),
      );
      expect(constants['inlinePartCeiling'], lessThan(bodyPartSize));
    });

    test('a part of another size than the record says is corruption', () async {
      final name = _name('part_sizes');
      final backend = IndexedDbBackend(databaseName: name);
      addTearDown(backend.dispose);
      await backend.write('short', _bytes(10));
      await backend.write('long', _bytes(_partSize + 10));
      for (final (key, index, size) in [
        ('short', 0, 9),
        ('long', 0, _partSize - 1),
      ]) {
        final generation =
            (await _recordOf(name, key))!['generation']! as String;
        await _putPartRow(name, key, generation, index, _bytes(size));
        final corrupted = throwsA(isA<CorruptedObjectError>());
        await expectLater(backend.read(key), corrupted);
        await expectLater(
          backend.readRange(key, start: 0, length: 2),
          corrupted,
        );
        await expectLater(
          backend.capabilities.materializer!.materialize(key),
          corrupted,
        );
      }
    }, timeout: t(30));

    test('a part is read whichever of the two it is, at any size', () async {
      final name = _name('other_choice');
      final backend = IndexedDbBackend(databaseName: name);
      addTearDown(backend.dispose);
      final small = _bytes(10);
      final large = _bytes(inlinePartLimit * 2);
      await backend.write('small', small);
      await backend.write('large', large);
      for (final (key, asBlob) in [('small', true), ('large', false)]) {
        final generation =
            (await _recordOf(name, key))!['generation']! as String;
        final bytes = key == 'small' ? small : large;
        await rawPut(
          name,
          'parts',
          <JSAny>[key.toJS, generation.toJS, 0.toJS].toJS,
          asBlob ? web.Blob(<web.BlobPart>[bytes.toJS].toJS) : bytes.toJS,
        );
        expect(await backend.read(key), bytes);
        expect(
          await backend.readRange(key, start: 2, length: 5),
          bytes.sublist(2, 7),
        );
      }
    }, timeout: t(30));

    test('a listing reads objects only and no part', () async {
      final name = _name('list');
      final backend = IndexedDbBackend(databaseName: name);
      addTearDown(backend.dispose);
      await backend.write('a', _bytes(10));
      await backend.write('b', _bytes(20));

      final gets = _recordStoreCalls('get');
      final getAll = _recordStoreCalls('getAll');
      final getAllKeys = _recordStoreCalls('getAllKeys');
      final page = await backend.listPage('', limit: 10, withInfo: true);
      expect(page.entries.map((e) => e.key), ['a', 'b']);
      expect(gets.where((c) => c.store == 'parts'), isEmpty);
      expect(getAll.where((c) => c.store == 'parts'), isEmpty);
      expect(getAllKeys.where((c) => c.store == 'parts'), isEmpty);
      expect(getAll.where((c) => c.store == 'objects'), hasLength(1));
      _restorePatches();

      final headGets = _recordStoreCalls('get');
      await backend.head('a');
      expect(headGets.where((c) => c.store == 'parts'), isEmpty);
      expect(headGets.where((c) => c.store == 'objects'), isNotEmpty);
    }, timeout: t(30));
  });

  group('writes and crashes', () {
    test('a streamed write puts one part per transaction and switches the '
        'record in the last', () async {
      final name = _name('write');
      final backend = IndexedDbBackend(databaseName: name);
      addTearDown(backend.dispose);
      final data = _bytes(_partSize + 100);
      final opened = _recordTransactions();
      final puts = _recordStoreCalls('put');

      await backend.writeStream('k', Stream.value(data));

      final partsPuts = puts.where((c) => c.store == 'parts').toList();
      expect(partsPuts, hasLength(2));
      final objectPuts = puts
          .where((c) => c.store == 'objects' && c.key == 'k')
          .toList();
      expect(objectPuts, hasLength(1));
      final readwrite = opened.where((t) => t.mode == 'readwrite').toList();
      // The commit holds the parts store too: it counts what it names.
      expect(readwrite.map((t) => t.stores), [
        ['parts'],
        ['parts'],
        ['objects', 'parts', 'reserved'],
      ]);
      // The record's transaction is the last write transaction.
      expect(readwrite.last.stores, contains('objects'));
      expect(await backend.read('k'), data);
    }, timeout: t(30));

    test('while a write fills, the old object stays whole and the record does '
        'not move', () async {
      final name = _name('filling');
      final backend = IndexedDbBackend(databaseName: name);
      addTearDown(backend.dispose);
      final old = _bytes(50, 2);
      await backend.write('k', old);
      final oldRev = (await _recordOf(name, 'k'))!['rev'];

      final release = Completer<void>();
      final started = Completer<void>();
      Stream<List<int>> controlled() async* {
        yield _bytes(_partSize, 3);
        started.complete();
        await release.future;
        yield _bytes(100, 4);
      }

      final pending = backend.writeStream('k', controlled());
      await started.future;
      // The first part is stored; the record still names the old object.
      expect(await backend.read('k'), old);
      expect((await _recordOf(name, 'k'))!['rev'], oldRev);
      release.complete();
      await pending;
      expect((await _recordOf(name, 'k'))!['rev'], isNot(oldRev));
    }, timeout: t(30));

    test('a stream that dies between parts leaves the old object whole and no '
        'record of the new one', () async {
      final name = _name('between');
      final backend = IndexedDbBackend(databaseName: name);
      addTearDown(backend.dispose);
      final old = _bytes(50, 5);
      await backend.write('k', old);
      final oldRecord = (await _recordOf(name, 'k'))!;

      Stream<List<int>> failing() async* {
        yield _bytes(_partSize, 6);
        throw StateError('source died between parts');
      }

      await expectLater(backend.writeStream('k', failing()), throwsA(anything));
      expect(await backend.read('k'), old);
      expect((await _recordOf(name, 'k'))!['rev'], oldRecord['rev']);
      await backend.capabilities.leftovers!.sweep();
      final rows = await _partRows(name);
      expect(rows.where((k) => k[1] != oldRecord['generation']), isEmpty);
    }, timeout: t(30));

    test('a part put that fails mid-way leaves the old object whole and no '
        'record of the new one', () async {
      final name = _name('midpart');
      final backend = IndexedDbBackend(databaseName: name);
      addTearDown(backend.dispose);
      final old = _bytes(50, 7);
      await backend.write('k', old);
      final oldRecord = (await _recordOf(name, 'k'))!;

      _throwOnNthPut(1, 'UnknownError', onlyStore: 'parts');
      await expectLater(
        backend.writeStream('k', Stream.value(_bytes(_partSize + 100, 8))),
        throwsA(isA<WriteError>()),
      );
      _restorePatches();

      expect(await backend.read('k'), old);
      expect((await _recordOf(name, 'k'))!['rev'], oldRecord['rev']);
      await backend.capabilities.leftovers!.sweep();
      final rows = await _partRows(name);
      expect(rows.where((k) => k[1] != oldRecord['generation']), isEmpty);
    }, timeout: t(30));

    test('a commit that fails leaves the old object whole and no record of '
        'the new one', () async {
      final name = _name('commitfail');
      final backend = IndexedDbBackend(databaseName: name);
      addTearDown(backend.dispose);
      final old = _bytes(50, 9);
      await backend.write('k', old);
      final oldRecord = (await _recordOf(name, 'k'))!;

      _throwOnPut('UnknownError', onlyStore: 'objects', skipEmptyKey: true);
      await expectLater(
        backend.write('k', _bytes(100, 10)),
        throwsA(isA<WriteError>()),
      );
      _restorePatches();

      expect(await backend.read('k'), old);
      expect((await _recordOf(name, 'k'))!['rev'], oldRecord['rev']);
      await backend.capabilities.leftovers!.sweep();
      final rows = await _partRows(name);
      expect(rows.where((k) => k[1] != oldRecord['generation']), isEmpty);
    }, timeout: t(30));

    test(
      'a refused condition or key conflict writes no record and no part',
      () async {
        final name = _name('refused');
        final backend = IndexedDbBackend(databaseName: name);
        addTearDown(backend.dispose);
        await backend.write('a', _bytes(10));
        await backend.write('b/x', _bytes(10));
        final rowsBefore = await _partRows(name);

        await expectLater(
          backend.write('a', _bytes(20), const WriteOptions(ifAbsent: true)),
          throwsA(isA<PreconditionFailedError>()),
        );
        await expectLater(
          backend.write(
            'a',
            _bytes(20),
            const WriteOptions(ifMatch: 'r00000000000000000000000000000000'),
          ),
          throwsA(isA<PreconditionFailedError>()),
        );
        await expectLater(
          backend.write('a/x', _bytes(20)),
          throwsA(isA<KeyConflictError>()),
        );
        await expectLater(
          backend.write('b', _bytes(20)),
          throwsA(isA<KeyConflictError>()),
        );
        await expectLater(
          backend.write('b/x/z', _bytes(20)),
          throwsA(isA<KeyConflictError>()),
        );
        await backend.capabilities.leftovers!.sweep();
        expect(await _partRows(name), hasLength(rowsBefore.length));
        expect(await backend.read('a'), _bytes(10));
      },
      timeout: t(30),
    );
  });

  group('the generation lease and the sweep', () {
    test(
      'a handle holds the generation lock shared until it is disposed',
      () async {
        final name = _name('handlelease');
        final backend = IndexedDbBackend(databaseName: name);
        addTearDown(backend.dispose);
        await backend.write('k', _bytes(10));
        final lease = await _leaseOf(name, 'k');
        final lockName = _generationLock(name, lease);

        final handle = await backend.capabilities.materializer!.materialize(
          'k',
        );
        final held = await _locks(lockName);
        expect(held.where((l) => l.held && l.mode == 'shared'), hasLength(1));

        await handle.dispose();
        expect(await _locks(lockName), isEmpty);
      },
      timeout: t(30),
    );

    test(
      'the writer sweeps the replaced generation after its commit',
      () async {
        final name = _name('writersweep');
        final backend = IndexedDbBackend(databaseName: name);
        addTearDown(backend.dispose);
        await backend.write('k', _bytes(_partSize + 50, 1));
        final firstGen = (await _recordOf(name, 'k'))!['generation'];

        await backend.write('k', _bytes(50, 2));

        final rows = await _partRows(name);
        expect(rows.where((k) => k[1] == firstGen), isEmpty);
        expect(await backend.read('k'), _bytes(50, 2));
      },
      timeout: t(30),
    );

    test(
      'the sweep takes a generation only under its exclusive lock',
      () async {
        final name = _name('sweeplease');
        final backend = IndexedDbBackend(databaseName: name);
        addTearDown(backend.dispose);
        await backend.write('k', _bytes(10));
        const orphan = '0123456789abcdef';
        await _putPartRow(name, 'gone', orphan, 0, _bytes(5));
        await _putPartRow(name, 'gone', orphan, 1, _bytes(5));
        final lockName = _generationLock(name, orphan);

        // A reader holds the generation shared: the sweep must leave it.
        final letGoReader = await _holdShared(lockName);
        await backend.capabilities.leftovers!.sweep();
        expect(
          (await _partRows(name)).where((k) => k[1] == orphan),
          hasLength(2),
        );
        await letGoReader();

        // A writer holds it exclusive: the sweep must leave it too.
        final letGoWriter = await _holdExclusive(lockName);
        await backend.capabilities.leftovers!.sweep();
        expect(
          (await _partRows(name)).where((k) => k[1] == orphan),
          hasLength(2),
        );
        await letGoWriter();

        // No holder: the sweep removes both parts.
        await backend.capabilities.leftovers!.sweep();
        expect((await _partRows(name)).where((k) => k[1] == orphan), isEmpty);
      },
      timeout: t(30),
    );

    test('the opening step sweeps an orphan generation once', () async {
      final name = _name('opensweep');
      final first = IndexedDbBackend(databaseName: name);
      await first.write('k', _bytes(10));
      await first.dispose();
      const orphan = 'fedcba9876543210';
      await _putPartRow(name, 'gone', orphan, 0, _bytes(5));

      final second = IndexedDbBackend(databaseName: name);
      addTearDown(second.dispose);
      expect(await second.exists('k'), isTrue);
      await indexedDbBackendSettled(second);
      expect((await _partRows(name)).where((k) => k[1] == orphan), isEmpty);
    }, timeout: t(30));

    test('clearBucket never deletes the database while open', () async {
      final name = _name('clear');
      final backend = IndexedDbBackend(databaseName: name);
      addTearDown(backend.dispose);
      await backend.write('k', _bytes(10));
      final handle = await backend.capabilities.materializer!.materialize('k');
      addTearDown(handle.dispose);

      var deletes = 0;
      final proto = _prototype('IDBFactory');
      _patch(
        proto,
        'deleteDatabase',
        _afterCall(proto.getProperty<JSFunction>('deleteDatabase'.toJS), (
          JSObject self,
          JSAny? result,
          JSObject args,
        ) {
          deletes++;
        }),
      );
      await backend.deletePrefix('');
      _restorePatches();

      expect(deletes, 0);
      expect(await backend.exists('k'), isFalse);
      expect(await _fetchUrl(handle.uri.toString()), _bytes(10));
    }, timeout: t(30));

    test(
      'a readStream in progress survives a replace from another instance',
      () async {
        final name = _name('streamlease');
        final a = IndexedDbBackend(databaseName: name);
        final b = IndexedDbBackend(databaseName: name);
        addTearDown(a.dispose);
        addTearDown(b.dispose);
        final old = _bytes(_partSize + 100, 11);
        await a.write('k', old);

        final seen = BytesBuilder(copy: false);
        final firstPart = Completer<void>();
        final resume = Completer<void>();
        late final StreamSubscription<List<int>> subscription;
        subscription = a.readStream('k').listen((chunk) {
          seen.add(chunk);
          if (!firstPart.isCompleted) {
            firstPart.complete();
            subscription.pause();
            unawaited(resume.future.then((_) => subscription.resume()));
          }
        });
        await firstPart.future;
        await b.write('k', _bytes(100, 12));
        resume.complete();
        await subscription.asFuture<void>();
        await subscription.cancel();

        expect(seen.takeBytes(), old);
      },
      timeout: t(30),
    );

    test('a full read and a slice of a handle and a range of a reader keep the '
        'version taken across replace, delete, clearBucket, dispose and a '
        'second instance\'s sweep', () async {
      final name = _name('kept_version');
      final backend = IndexedDbBackend(databaseName: name);
      final other = IndexedDbBackend(databaseName: name);
      addTearDown(backend.dispose);
      addTearDown(other.dispose);
      // Both parts are Blobs, whose reads the patch below holds.
      final old = _bytes(_partSize + 2 * inlinePartLimit, 13);
      final tail = old.sublist(old.length - 100);
      await backend.write('k', old);
      final oldGen = (await _recordOf(name, 'k'))!['generation'];

      var checks = 0;
      var bad = 0;
      final handle = await backend.capabilities.materializer!.materialize('k');
      final parts = await rawPartBlobs(name);
      expect(parts, hasLength(2));
      final composite = web.Blob(
        <web.BlobPart>[for (final part in parts) part as web.BlobPart].toJS,
      );
      Future<Uint8List> readerRange() async {
        const length = 150;
        final start = old.length - length;
        final out = BytesBuilder(copy: false);
        for (var n = start ~/ _partSize; n * _partSize < old.length; n++) {
          final partStart = n * _partSize;
          final lo = max(start, partStart) - partStart;
          final hi = min(old.length, partStart + _partSize) - partStart;
          final buffer = await parts[n].slice(lo, hi).arrayBuffer().toDart;
          out.add(buffer.toDart.asUint8List());
        }
        return out.takeBytes();
      }

      Future<void> check(String label) async {
        Future<void> reader(
          String kind,
          Future<Uint8List> Function() read,
          bool Function(Uint8List) right,
        ) async {
          checks++;
          try {
            if (!right(await read())) bad++;
          } catch (_) {
            bad++;
          }
        }

        await reader(
          'handle full read',
          () => _fetchUrl(handle.uri.toString()),
          (bytes) => _sameBytes(bytes, old),
        );
        await reader('handle slice', () async {
          final buffer = await composite
              .slice(old.length - 100, old.length)
              .arrayBuffer()
              .toDart;
          return buffer.toDart.asUint8List();
        }, (bytes) => _sameBytes(bytes, tail));
        await reader(
          'reader range',
          readerRange,
          (bytes) => _sameBytes(bytes, old.sublist(old.length - 150)),
        );
      }

      // A range read in progress holds the lease while the steps run.
      final arrayBuffer = _prototype('Blob')
          .getProperty<JSFunction>('arrayBuffer'.toJS);
      final arrived = Completer<void>();
      final releaseRange = Completer<void>();
      var held = false;
      final factory = globalContext
          .getProperty<JSFunction>('Function'.toJS)
          .callAsConstructor<JSFunction>(
            'original'.toJS,
            'arrived'.toJS,
            'release'.toJS,
            'return (function () {'
                    ' var held = false;'
                    ' return function () {'
                    '   if (!held) {'
                    '     held = true;'
                    '     arrived();'
                    '     return release.then(() => original.apply(this, arguments));'
                    '   }'
                    '   return original.apply(this, arguments); };'
                    ' })()'
                .toJS,
          );
      _patch(
        _prototype('Blob'),
        'arrayBuffer',
        factory.callAsFunction(
          null,
          arrayBuffer,
          (() {
            if (!arrived.isCompleted) arrived.complete();
          }).toJS,
          releaseRange.future.then<JSAny?>((_) => null).toJS,
        ),
      );
      final rangeFuture = backend.readRange(
        'k',
        start: old.length - 100,
        length: 100,
      );
      await arrived.future;
      held = true;
      _restorePatches();

      expect(held, isTrue);
      await check('taken');

      await other.write('k', _bytes(200, 14));
      await check('after replace');
      expect((await _partRows(name)).where((k) => k[1] == oldGen), isNotEmpty);

      await other.delete('k');
      await check('after delete');
      expect((await _partRows(name)).where((k) => k[1] == oldGen), isNotEmpty);

      await other.deletePrefix('');
      await check('after clearBucket');
      expect((await _partRows(name)).where((k) => k[1] == oldGen), isNotEmpty);

      await backend.dispose();
      await check('after backend dispose');
      await other.capabilities.leftovers!.sweep();
      await check('after second instance sweep');
      expect(
        (await _partRows(name)).where((k) => k[1] == oldGen),
        isNotEmpty,
        reason: 'the held lease keeps the generation from the sweep',
      );

      releaseRange.complete();
      expect(await rangeFuture, tail);
      await handle.dispose();
      await other.capabilities.leftovers!.sweep();
      expect((await _partRows(name)).where((k) => k[1] == oldGen), isEmpty);
      expect(checks, 18);
      expect(bad, 0);
    }, timeout: t(60));
  });

  group('a store that cannot open', () {
    test('a refused open is a StoreOpenError with the system name and '
        'message', () async {
      final name = _name('openfail');
      final backend = IndexedDbBackend(databaseName: name);
      addTearDown(backend.dispose);
      final proto = _prototype('IDBFactory');
      final original = proto.getProperty<JSFunction>('open'.toJS);
      final factory = globalContext
          .getProperty<JSFunction>('Function'.toJS)
          .callAsConstructor<JSFunction>(
            'original'.toJS,
            'return function () {'
                    ' var req = { error: new DOMException("no room for you", "UnknownError") };'
                    ' queueMicrotask(function () { if (req.onerror) req.onerror({}); });'
                    ' return req; };'
                .toJS,
          );
      _patch(proto, 'open', factory.callAsFunction(null, original));
      await expectLater(
        backend.exists('k'),
        throwsA(
          isA<StoreOpenError>()
              .having((e) => e.causeName, 'causeName', 'UnknownError')
              .having((e) => e.causeMessage, 'causeMessage', 'no room for you'),
        ),
      );
      _restorePatches();

      final throwing = globalContext
          .getProperty<JSFunction>('Function'.toJS)
          .callAsConstructor<JSFunction>(
            'return function () { throw new DOMException("blocked by policy", "SecurityError"); };'
                .toJS,
          );
      _patch(proto, 'open', throwing.callAsFunction(null));
      await expectLater(
        backend.exists('k'),
        throwsA(
          isA<StoreOpenError>()
              .having((e) => e.causeName, 'causeName', 'SecurityError')
              .having(
                (e) => e.causeMessage,
                'causeMessage',
                'blocked by policy',
              ),
        ),
      );
    }, timeout: t(30));
  });

  group('a store that cannot open names the call', () {
    for (final (error, thrown) in [
      ('UnknownError', false),
      ('UnknownError', true),
      ('QuotaExceededError', false),
      ('QuotaExceededError', true),
    ]) {
      test('$error ${thrown ? 'thrown by open' : 'of the open request'}: a read '
          'and a write give the same error, each with its own key and the '
          'cause, and the next call opens it', () async {
        final backend = IndexedDbBackend(
          databaseName: _name('openkey$error$thrown'),
        );
        addTearDown(backend.dispose);
        final proto = _prototype('IDBFactory');
        final refusing = globalContext
            .getProperty<JSFunction>('Function'.toJS)
            .callAsConstructor<JSFunction>(
              (thrown
                      ? 'throw new DOMException("no room", "$error");'
                      : 'var req = { error: new DOMException("no room", "$error") };'
                            ' queueMicrotask(function () { if (req.onerror) req.onerror({}); });'
                            ' return req;')
                  .toJS,
            );
        final calls = <String, Future<void> Function()>{
          'k': () => backend.read('k'),
          'k2': () => backend.write('k2', _bytes(3)),
          'k3': () => backend.readStream('k3').drain<void>(),
          'd/': () => backend.listPage('d/', limit: 1),
          '': () => backend.capabilities.clearer!.clear(),
        };
        for (final MapEntry(key: key, value: call) in calls.entries) {
          _patch(proto, 'open', refusing);
          await expectLater(
            call(),
            throwsA(
              error == 'QuotaExceededError'
                  ? isA<StorageFullError>()
                        .having((e) => e.key, 'key', key)
                        .having((e) => e.cause, 'cause', '$error: no room')
                  : isA<StoreOpenError>()
                        .having((e) => e.key, 'key', key)
                        .having((e) => e.causeName, 'causeName', error)
                        .having((e) => e.causeMessage, 'message', 'no room')
                        .having((e) => e.cause, 'cause', '$error: no room'),
            ),
            reason: key,
          );
          _restorePatches();
        }
        await backend.write('k', _bytes(3));
        expect(await backend.read('k'), _bytes(3));
      }, timeout: t(30));
    }
  });

  group('a full store', () {
    test('a delete succeeds on a full store and a failed write leaves no '
        'record and the old object whole', () async {
      final name = _name('full');
      final backend = IndexedDbBackend(databaseName: name);
      addTearDown(backend.dispose);
      final old = _bytes(50, 15);
      await backend.write('k', old);
      final oldRecord = (await _recordOf(name, 'k'))!;

      // The parts store refuses every new part, as a full quota does.
      _throwOnPut('QuotaExceededError', onlyStore: 'parts');
      await expectLater(
        backend.write('fresh', _bytes(100, 16)),
        throwsA(isA<StorageFullError>()),
      );
      await expectLater(
        backend.write('k', _bytes(100, 17)),
        throwsA(isA<StorageFullError>()),
      );
      expect(await backend.exists('fresh'), isFalse);
      expect(await backend.read('k'), old);
      expect((await _recordOf(name, 'k'))!['rev'], oldRecord['rev']);

      // The objects store refuses every new record, and the delete still
      // succeeds: deleting writes no part and no record.
      _restorePatches();
      _throwOnPut(
        'QuotaExceededError',
        onlyStore: 'objects',
        skipEmptyKey: true,
      );
      await backend.delete('k');
      _restorePatches();
      expect(await backend.exists('k'), isFalse);
      expect(await backend.exists('fresh'), isFalse);
      await backend.capabilities.leftovers!.sweep();
      expect((await _partRows(name)).where((k) => k[0] == 'fresh'), isEmpty);
    }, timeout: t(30));
  });

  group('a move', () {
    for (final encrypted in [false, true]) {
      final label = encrypted ? 'over EncryptedBackend' : 'on IndexedDbBackend';
      StorageBackend wrap(IndexedDbBackend idb) =>
          encrypted ? encryptedOver(idb) : idb;

      test(
        '$label keeps the written time, metadata and content type',
        () async {
          final name = _name('movetime');
          final idb = IndexedDbBackend(databaseName: name);
          addTearDown(idb.dispose);
          final scope = StorageScope(wrap(idb), keyPrefix: 'u');
          final data = _bytes(64 * 1024 * 2 + 100, 3);
          final old = DateTime.utc(2020, 1, 1);
          await scope.write(
            'a',
            data,
            const WriteOptions(contentType: 'c/t', metadata: {'m': '1'}),
          );
          await restampObjectRecord(name, 'u/a', old);
          expect((await scope.head('a'))!.lastModified, old);

          await scope.move('a', 'b');

          final info = (await scope.head('b'))!;
          expect(info.lastModified, old);
          expect(info.contentType, 'c/t');
          expect(info.metadata, {'m': '1'});
          expect(await scope.read('b'), data);
        },
        timeout: t(30),
      );

      test('$label reads back whole and leaves no record or part under the '
          'source', () async {
        final name = _name('movetime');
        final idb = IndexedDbBackend(databaseName: name);
        addTearDown(idb.dispose);
        final scope = StorageScope(wrap(idb), keyPrefix: 'u');
        final data = _bytes(64 * 1024 * 2 + 100, 3);
        await scope.write('a', data);

        await scope.move('a', 'b');

        expect(await scope.read('b'), data);
        expect(await scope.exists('a'), isFalse);
        final objects = await rawObjectKeys(name);
        expect(objects.where((k) => k.startsWith('u/a')), isEmpty);
        expect(objects.where((k) => k.startsWith('u/b')), isNotEmpty);
        final rows = await rawPartRows(name);
        expect(rows.where((r) => (r[0]! as String).startsWith('u/a')), isEmpty);
        expect(
          rows.where((r) => (r[0]! as String).startsWith('u/b')),
          isNotEmpty,
        );
      }, timeout: t(30));

      test(
        '$label replaces the destination leaving one generation of parts',
        () async {
          final name = _name('movetime');
          final idb = IndexedDbBackend(databaseName: name);
          addTearDown(idb.dispose);
          final scope = StorageScope(wrap(idb), keyPrefix: 'u');
          final data = _bytes(_partSize + 100, 13);
          await scope.write('a', data);
          await scope.write('b', Uint8List.fromList([1, 2, 3]));
          final sourceParts = (await rawPartRows(name))
              .where((r) => r[0] == 'u/a')
              .toList();
          expect(sourceParts.length, greaterThan(1));

          await scope.move('a', 'b');

          expect(await scope.read('b'), data);
          final rows = await rawPartRows(name);
          final destParts = rows.where((r) => r[0] == 'u/b').toList();
          expect(destParts, hasLength(sourceParts.length));
          expect(destParts.map((r) => r[1]).toSet(), hasLength(1));
          expect(rows.where((r) => r[0] == 'u/a'), isEmpty);
          expect((await rawObjectKeys(name)).where((k) => !isStateKey(k)), [
            'u/b',
          ]);
        },
        timeout: t(60),
      );
    }
  });

  group('F3: a record field this build does not know', () {
    test(
      'stays in the objects row through replaceMetadata and stamp',
      () async {
        final name = _name('f3');
        final backend = IndexedDbBackend(databaseName: name);
        addTearDown(backend.dispose);
        await backend.write(
          'k',
          _bytes(10),
          const WriteOptions(contentType: 'text/plain', metadata: {'m': '1'}),
        );
        final planted = (await rawObjectRecord(name, 'k'))!
          ..['futureField'] = 'kept';
        await rawPut(name, 'objects', 'k'.toJS, planted.jsify() as JSObject);

        await backend.replaceMetadata(
          'k',
          contentType: 'text/plain',
          metadata: const {'m': '2'},
        );
        expect(
          (await rawObjectRecord(name, 'k'))!['futureField'],
          'kept',
          reason: 'replaceMetadata dropped the field',
        );

        final etag = (await backend.head('k'))!.etag!;
        await backend.capabilities.ageStamps!.stamp(
          'k',
          agedFrom: DateTime.utc(2025),
          ifMatch: etag,
        );
        expect(
          (await rawObjectRecord(name, 'k'))!['futureField'],
          'kept',
          reason: 'stamp dropped the field',
        );
      },
      timeout: t(30),
    );

    test('a write over the key drops the field: a new object is born with '
        'none', () async {
      final name = _name('f3_write');
      final backend = IndexedDbBackend(databaseName: name);
      addTearDown(backend.dispose);
      await backend.write(
        'k',
        _bytes(10),
        const WriteOptions(contentType: 'text/plain', metadata: {'m': '1'}),
      );
      final planted = (await rawObjectRecord(name, 'k'))!
        ..['futureField'] = 'kept';
      await rawPut(name, 'objects', 'k'.toJS, planted.jsify() as JSObject);

      await backend.write('k', _bytes(12));
      expect(
        (await rawObjectRecord(name, 'k'))!.containsKey('futureField'),
        isFalse,
        reason: 'a write over the record kept the field',
      );
    }, timeout: t(30));

    test('a copy starts with none, and the source keeps its own', () async {
      final name = _name('f3_copy');
      final backend = IndexedDbBackend(databaseName: name);
      addTearDown(backend.dispose);
      await backend.write(
        'k',
        _bytes(10),
        const WriteOptions(contentType: 'text/plain', metadata: {'m': '1'}),
      );
      final planted = (await rawObjectRecord(name, 'k'))!
        ..['futureField'] = 'kept';
      await rawPut(name, 'objects', 'k'.toJS, planted.jsify() as JSObject);

      await backend.copy('k', 'copied');
      expect(
        (await rawObjectRecord(name, 'copied'))!.containsKey('futureField'),
        isFalse,
        reason: 'copy gave the copy the source\'s field',
      );
      expect(
        (await rawObjectRecord(name, 'k'))!['futureField'],
        'kept',
        reason: 'copy took the source\'s field away',
      );
    }, timeout: t(30));

    test('a move carries the source\'s field and none of the destination\'s, '
        'onto a key that already holds an object', () async {
      final name = _name('f3_move');
      final backend = IndexedDbBackend(databaseName: name);
      addTearDown(backend.dispose);
      await backend.write(
        'src',
        _bytes(10),
        const WriteOptions(contentType: 'text/plain', metadata: {'m': '1'}),
      );
      final source = (await rawObjectRecord(name, 'src'))!
        ..['futureField'] = 'kept';
      await rawPut(name, 'objects', 'src'.toJS, source.jsify() as JSObject);
      await backend.write('dst', _bytes(3));
      final dest = (await rawObjectRecord(name, 'dst'))!..['other'] = 2;
      await rawPut(name, 'objects', 'dst'.toJS, dest.jsify() as JSObject);

      await backend.capabilities.mover!.move('src', 'dst');

      final moved = (await rawObjectRecord(name, 'dst'))!;
      expect(moved['futureField'], 'kept');
      expect(moved.containsKey('other'), isFalse);
      expect(await rawObjectRecord(name, 'src'), isNull);
    }, timeout: t(30));

    test('a copy onto a key that holds an object with another field has '
        'neither', () async {
      final name = _name('f3_copy_onto');
      final backend = IndexedDbBackend(databaseName: name);
      addTearDown(backend.dispose);
      await backend.write(
        'src',
        _bytes(10),
        const WriteOptions(contentType: 'text/plain', metadata: {'m': '1'}),
      );
      final source = (await rawObjectRecord(name, 'src'))!
        ..['futureField'] = 'kept';
      await rawPut(name, 'objects', 'src'.toJS, source.jsify() as JSObject);
      await backend.write('dst', _bytes(3));
      final dest = (await rawObjectRecord(name, 'dst'))!..['other'] = 2;
      await rawPut(name, 'objects', 'dst'.toJS, dest.jsify() as JSObject);

      await backend.copy('src', 'dst');

      final copied = (await rawObjectRecord(name, 'dst'))!;
      expect(copied.containsKey('futureField'), isFalse);
      expect(copied.containsKey('other'), isFalse);
    }, timeout: t(30));
  });

  group('a store newer than this build', () {
    test('is refused with IncompatibleStoreError, nothing changes, and '
        'clearing the bucket is refused too', () async {
      final name = _name('newer');
      await _plantNewerDatabase(
        name,
        databaseVersionOf(indexedDbSchemaVersion + 1),
      );
      final backend = IndexedDbBackend(databaseName: name);
      addTearDown(backend.dispose);

      final refused = throwsA(
        isA<IncompatibleStoreError>()
            .having((e) => e.found, 'found', 3)
            .having((e) => e.opensOldest, 'opensOldest', 1)
            .having((e) => e.opensNewest, 'opensNewest', 2),
      );
      await expectLater(backend.exists('k'), refused);
      await expectLater(backend.read('k'), refused);
      await expectLater(backend.write('k', _bytes(3)), refused);
      await expectLater(backend.listPage('', limit: 10), refused);

      // Nothing changed.
      expect(await rawGet(name, 'future', 'row'.toJS), isNotNull);
      expect((await _databaseNames()).contains(name), isTrue);

      // clearBucket goes through the clearer capability and is refused too.
      await expectLater(backend.capabilities.clearer!.clear(), refused);
      expect(await rawGet(name, 'future', 'row'.toJS), isNotNull);
      expect((await _databaseNames()).contains(name), isTrue);
    }, timeout: t(30));

    test('a reserved format mark of a newer version refuses every operation '
        'and changes no row', () async {
      final name = _name('newer_mark');
      final writer = IndexedDbBackend(databaseName: name);
      addTearDown(writer.dispose);
      await writer.write('a', _bytes(10));
      await writer.write('b', _bytes(3));
      final mark =
          (await rawGet(name, indexedDbReservedStore, indexedDbFormatKey.toJS))!
              as JSObject;
      final rewritten = (mark.dartify()! as Map).cast<String, Object?>()
        ..['v'] = _newerIndexedDbVersion();
      await rawPut(
        name,
        indexedDbReservedStore,
        indexedDbFormatKey.toJS,
        rewritten.jsify()! as JSObject,
      );
      final before = await _rowImage(name);

      final operations = <String, Future<Object?> Function(IndexedDbBackend)>{
        'write': (b) => b.write('c', _bytes(5)),
        'writeStream': (b) => b.writeStream('c', Stream.value(_bytes(5))),
        'read': (b) => b.read('a'),
        'exists': (b) => b.exists('a'),
        'head': (b) => b.head('a'),
        'listPage': (b) => b.listPage('', limit: 10),
        'delete': (b) => b.delete('a'),
        'copy': (b) => b.copy('a', 'c'),
        'move': (b) => b.capabilities.mover!.move('a', 'c'),
        'replaceMetadata': (b) => b.replaceMetadata('a', metadata: {'k': 'v'}),
        'deletePrefix': (b) => b.deletePrefix(''),
        'clear': (b) => b.capabilities.clearer!.clear(),
      };
      for (final entry in operations.entries) {
        final backend = IndexedDbBackend(databaseName: name);
        await expectLater(
          entry.value(backend),
          throwsA(isA<IncompatibleStoreError>()),
          reason: '${entry.key} was not refused',
        );
        await backend.dispose();
      }
      expect(await _rowImage(name), before);
    }, timeout: t(60));
  });
}

int _newerIndexedDbVersion() =>
    formatSpecs['indexed_db']!.map((spec) => spec.major).reduce(max) + 1;

/// Every row of every store of the database [name], as values a test can
/// compare: a blob by its bytes, a map by its fields.
Future<Map<String, Object?>> _rowImage(String name) async {
  final image = <String, Object?>{};
  for (final store in await _storeNames(name)) {
    final keys = await rawAllKeys(name, store);
    final values = await rawAllValues(name, store);
    for (var i = 0; i < keys.length; i++) {
      image['$store/${await _comparable(keys[i])}'] = await _comparable(
        values[i],
      );
    }
  }
  return image;
}

Future<Object?> _comparable(JSAny? value) async {
  if (value == null) return null;
  if (value.isA<JSString>()) return (value as JSString).toDart;
  if (value.isA<JSNumber>()) return (value as JSNumber).toDartDouble;
  if (value.isA<web.Blob>()) {
    final blob = value as web.Blob;
    final buffer = await blob.arrayBuffer().toDart;
    return base64Encode(buffer.toDart.asUint8List());
  }
  if (value.isA<JSObject>()) return (value as JSObject).dartify();
  return value.toString();
}
