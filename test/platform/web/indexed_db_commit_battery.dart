/// What the raw IndexedDB backend reports about a failed write —
/// browser-only by nature: the cases patch the browser's own IndexedDB
/// classes and read the result back through the real database. Invoked ONLY
/// by the web suite.
///
/// What these cases do NOT prove: a real quota abort in a real commit. That
/// needs the origin's quota to be forced low, which a test page cannot do
/// portably. They prove the mapping (which failures become
/// [StorageFullError]) and the waiting (a write is reported done only
/// after its transaction completed), by making the browser's own classes
/// misbehave at the points where the real failure would show.
library;

import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/src/backends/indexed_db/indexed_db_backend_web.dart'
    show indexedDbBackendOpening, indexedDbBackendSettled;
import 'package:cellar/src/backends/indexed_db/indexed_db_connections.dart'
    show awaitClosedConnections, connectionClosed, connectionOpened;
import 'package:cellar/src/backends/indexed_db/store/idb_connection.dart'
    show mayChangeOverForTests;
import 'package:cellar/src/backends/indexed_db/store/idb_requests.dart'
    show commit, mapReadFailure, mapWriteFailure;
import 'package:cellar/src/testing/kit/list_all.dart';
import 'package:cellar/src/testing/kit/real_time.dart';
import 'package:test/test.dart';
import 'package:web/web.dart' as web;

import '../../harness/step_log.dart';
import '../../harness/timeouts.dart';
import 'indexed_db_helpers.dart';

JSObject _jsError(String name, [String message = 'm']) {
  final error = globalContext
      .getProperty<JSFunction>('Error'.toJS)
      .callAsConstructor<JSObject>(message.toJS);
  error.setProperty('name'.toJS, name.toJS);
  return error;
}

// ── Patching the browser's own classes ──
//
// A patch replaces one method on a prototype of the page. Every patch is
// recorded here and undone by [_restorePatches] in a tearDown: a patch that
// outlives its test corrupts every later test in the same Chrome page.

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
  _commitAborted = false;
}

/// Whether [_abortAtCommit] has aborted the commit it waits for.
bool _commitAborted = false;

/// A JS function that calls [original], except on the object store
/// [onlyStore] (every store when null), where it throws a `DOMException`
/// named [name]. Built in JS so the throw leaves the browser the way a real
/// one does, not as a Dart throw.
JSFunction _throwingFunction(
  JSFunction original,
  String name,
  String? onlyStore,
) {
  final factory = globalContext
      .getProperty<JSFunction>('Function'.toJS)
      .callAsConstructor<JSFunction>(
        'original'.toJS,
        'return function () {'
                ' if (${onlyStore == null} || this.name === "$onlyStore") {'
                ' throw new DOMException("simulated", "$name"); }'
                ' return original.apply(this, arguments); };'
            .toJS,
      );
  return factory.callAsFunction(null, original)! as JSFunction;
}

/// Makes every read-write transaction abort at the moment it would commit:
/// when its last request has succeeded. The request's own `success` fires
/// first, so a caller that waits for the request alone sees a stored write
/// that the browser then throws away. With [onlyStore] set, only requests on
/// that object store count. With [commitKeySuffix] set, only a transaction
/// that puts a record whose key ends with it aborts: the commit of an object
/// (its manifest), not the transactions that put or remove chunks beside it.
void _abortAtCommit({String? onlyStore, String? commitKeySuffix}) {
  final proto = _prototype('IDBObjectStore');
  for (final method in const [
    'put',
    'delete',
    'get',
    'openKeyCursor',
    'openCursor',
  ]) {
    _patch(
      proto,
      method,
      _afterCall(proto.getProperty<JSFunction>(method.toJS), (
        JSObject self,
        JSAny? result,
        JSObject args,
      ) {
        final request = result! as web.IDBRequest;
        if (commitKeySuffix != null &&
            method == 'put' &&
            (_stringArgument(args, 1)?.endsWith(commitKeySuffix) ?? false)) {
          request.transaction?.setProperty('cellarCommit'.toJS, true.toJS);
        }
        _trackForAbort(
          request,
          onlyStore,
          requireCommit: commitKeySuffix != null,
        );
      }),
    );
  }
}

/// The string at [index] of a call's `arguments`, or null when it is not one.
String? _stringArgument(JSObject args, int index) {
  final value = args.getProperty<JSAny?>(index.toJS);
  return value.isA<JSString>() ? (value! as JSString).toDart : null;
}

/// One call to a method of an object store.
typedef _StoreCall = ({String store, String? key});

/// Records every call of `IDBObjectStore.prototype.[method]` into the
/// returned list, with the store it was made on and its first argument when
/// that is a string.
List<_StoreCall> _recordStoreCalls(String method, {int keyIndex = 0}) {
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
      calls.add((
        store: (self as web.IDBObjectStore).name,
        key: _stringArgument(args, keyIndex),
      ));
    }),
  );
  return calls;
}

/// Counts the steps of every cursor from now on (`IDBCursor.continue`); the
/// returned function reads the count.
int Function() _countCursorSteps() {
  var steps = 0;
  final proto = _prototype('IDBCursor');
  _patch(
    proto,
    'continue',
    _afterCall(proto.getProperty<JSFunction>('continue'.toJS), (
      JSObject self,
      JSAny? result,
      JSObject args,
    ) {
      steps++;
    }),
  );
  return () => steps;
}

/// A JS function that calls [original] with the caller's own `this` and
/// arguments, then calls [hook] with `this`, the result and the `arguments`
/// object. Built in JS so every arity the page's code uses reaches
/// [original] unchanged.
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

/// Whether [value] is a cursor, which stays the same open request through
/// every record it visits.
bool _isCursor(JSAny? value) =>
    value.isA<JSObject>() && (value! as JSObject).has('continue');

void _trackForAbort(
  web.IDBRequest request,
  String? onlyStore, {
  bool requireCommit = false,
}) {
  final tx = request.transaction;
  if (tx == null || tx.mode != 'readwrite') return;
  if (onlyStore != null &&
      (request.source! as web.IDBObjectStore).name != onlyStore) {
    return;
  }
  int pending() =>
      (tx.getProperty<JSNumber?>('cellarPending'.toJS)?.toDartInt) ?? 0;
  void setPending(int value) =>
      tx.setProperty('cellarPending'.toJS, value.toJS);

  setPending(pending() + 1);
  // Added after the code under test has set its own handlers, so its
  // `success` handler runs first, as it would on a real late failure.
  scheduleMicrotask(() {
    request.addEventListener(
      'success',
      ((web.Event event) {
        if (_isCursor(request.result)) return;
        setPending(pending() - 1);
        final isCommit =
            tx.getProperty<JSBoolean?>('cellarCommit'.toJS)?.toDart ?? false;
        if (pending() != 0) return;
        if (!requireCommit) {
          tx.abort();
        } else if (isCommit || _commitAborted) {
          // Once a commit has been lost, so is every write after it: the
          // connection is gone, and a cleanup cannot repair what the commit
          // left behind.
          _commitAborted = true;
          tx.abort();
        }
      }).toJS,
    );
  });
}

/// Makes `IDBObjectStore.put` throw a `DOMException` named [name], on the
/// object store [onlyStore] alone when given.
void _throwOnPut(String name, {String? onlyStore}) {
  final proto = _prototype('IDBObjectStore');
  _patch(
    proto,
    'put',
    _throwingFunction(
      proto.getProperty<JSFunction>('put'.toJS),
      name,
      onlyStore,
    ),
  );
}

/// Makes `[className].prototype.[method]` (`IDBObjectStore` by default)
/// answer a request that fails: a request that has an `error` and calls its
/// `onerror` handler, as the browser does for a failed read. Only on the
/// object store [onlyStore] when given. Built in JS so the request is not a
/// Dart object.
void _failRequests(
  String method, {
  String? onlyStore,
  String className = 'IDBObjectStore',
}) {
  final proto = _prototype(className);
  final factory = globalContext
      .getProperty<JSFunction>('Function'.toJS)
      .callAsConstructor<JSFunction>(
        'original'.toJS,
        'return function () {'
                ' if (!(${onlyStore == null} || this.name === "$onlyStore")) {'
                ' return original.apply(this, arguments); }'
                ' var request = {'
                ' error: new DOMException("simulated read failure",'
                ' "UnknownError"), result: undefined };'
                ' queueMicrotask(function () {'
                ' if (request.onerror) request.onerror({}); }, 0);'
                ' return request; };'
            .toJS,
      );
  _patch(
    proto,
    method,
    factory.callAsFunction(null, proto.getProperty<JSFunction>(method.toJS)),
  );
}

/// Puts [value] under [key] in the object store [store] of the bucket
/// database [databaseName], straight through the browser, and waits for the
/// transaction to commit.
Future<void> _putRecord(
  String databaseName,
  String store,
  String key,
  JSAny value,
) async {
  final opened = Completer<web.IDBDatabase>();
  final open = web.window.self.indexedDB.open(databaseName);
  open.onsuccess = (web.Event event) {
    opened.complete(open.result as web.IDBDatabase);
  }.toJS;
  final db = await opened.future;
  try {
    final tx = db.transaction(store.toJS, 'readwrite');
    final done = Completer<void>();
    tx.oncomplete = (web.Event event) {
      done.complete();
    }.toJS;
    tx.objectStore(store).put(value, key.toJS);
    await done.future;
  } finally {
    db.close();
  }
}

/// Every key of the object store [store] of the bucket database [databaseName],
/// read straight through the browser.
Future<List<String>> _storeKeys(String databaseName, String store) async {
  final opened = Completer<web.IDBDatabase>();
  final open = web.window.self.indexedDB.open(databaseName);
  open.onsuccess = (web.Event event) {
    opened.complete(open.result as web.IDBDatabase);
  }.toJS;
  final db = await opened.future;
  try {
    final request = db
        .transaction(store.toJS, 'readonly')
        .objectStore(store)
        .getAllKeys();
    final done = Completer<List<String>>();
    request.onsuccess = (web.Event event) {
      done.complete([
        for (final key in (request.result! as JSArray<JSAny?>).toDart)
          (key! as JSString).toDart,
      ]);
    }.toJS;
    return await done.future;
  } finally {
    db.close();
  }
}

/// A stored record whose body is [body], with the fields a record has.
JSObject _recordWithBody(JSAny body) => JSObject()
  ..setProperty('body'.toJS, body)
  ..setProperty('writtenAt'.toJS, 1.toJS);

/// [call], failing the test at once, and saying so, when it does not
/// complete: a call that waits for ever is the failure under test.
Future<T> _orHang<T>(Future<T> call, String what) =>
    call.boundedStep(const Duration(seconds: 5), what);

/// Deletes the database [name], which ends only when no connection is left.
Future<void> _deleted(String name) {
  final gone = Completer<void>();
  final request = web.window.indexedDB.deleteDatabase(name);
  request.onsuccess = ((web.Event _) => gone.complete()).toJS;
  return gone.future;
}

/// Creates the database [name] with one object store, `records`, holding one
/// record, the way an engine's database would exist before a copy.
Future<void> _seedDatabase(String name) async {
  final opened = Completer<web.IDBDatabase>();
  final request = web.window.self.indexedDB.open(name, 1);
  request.onupgradeneeded = (web.IDBVersionChangeEvent event) {
    (request.result as web.IDBDatabase).createObjectStore('records');
  }.toJS;
  request.onsuccess = (web.Event event) {
    opened.complete(request.result as web.IDBDatabase);
  }.toJS;
  final db = await opened.future;
  final tx = db.transaction('records'.toJS, 'readwrite');
  final done = Completer<void>();
  tx.oncomplete = (web.Event event) {
    done.complete();
  }.toJS;
  tx.objectStore('records').put('v'.toJS, 'k'.toJS);
  await done.future;
  db.close();
}

/// Gives the database [name] two stores, `first` and [store], by an upgrade,
/// and a row in every store it holds.
Future<void> _addStoreWithRows(String name, String store) async {
  final probe = web.window.indexedDB.open(name);
  final current = Completer<web.IDBDatabase>();
  probe.onsuccess = ((web.Event _) {
    current.complete(probe.result as web.IDBDatabase);
  }).toJS;
  probe.onerror = ((web.Event _) {
    current.completeError(StateError('the open of $name failed'));
  }).toJS;
  final db = await current.future;
  final version = db.version;
  final names = [
    for (var i = 0; i < db.objectStoreNames.length; i++)
      db.objectStoreNames.item(i)!,
  ];
  db.close();

  final upgraded = Completer<void>();
  final request = web.window.indexedDB.open(name, version + 1);
  request.onupgradeneeded = ((web.Event _) {
    final upgrading = request.result as web.IDBDatabase;
    for (final each in ['first', store]) {
      if (!upgrading.objectStoreNames.contains(each)) {
        upgrading.createObjectStore(each);
      }
    }
  }).toJS;
  request.onsuccess = ((web.Event _) {
    (request.result as web.IDBDatabase).close();
    upgraded.complete();
  }).toJS;
  request.onerror = ((web.Event _) {
    upgraded.completeError(StateError('the upgrade of $name failed'));
  }).toJS;
  await upgraded.future;
  for (final each in {...names, 'first', store}) {
    await rawPut(name, each, 'k'.toJS, 'v'.toJS);
  }
}

/// One transaction a test saw opened.
typedef _Opened = ({String mode, String? durability, List<String> stores});

/// Records every `IDBDatabase.transaction` call into the returned list.
List<_Opened> _recordTransactions() {
  final opened = <_Opened>[];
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
      final mode = args.getProperty<JSAny?>(1.toJS);
      final options = args.getProperty<JSAny?>(2.toJS);
      final durability = options.isA<JSObject>()
          ? (options! as JSObject).getProperty<JSAny?>('durability'.toJS)
          : null;
      opened.add((
        mode: mode.isA<JSString>() ? (mode! as JSString).toDart : 'readonly',
        durability: durability.isA<JSString>()
            ? (durability! as JSString).toDart
            : null,
        stores: stores,
      ));
    }),
  );
  return opened;
}

Uint8List _bytes(int length) =>
    Uint8List.fromList(List<int>.generate(length, (i) => i & 0xFF));

void runIndexedDbCommitBattery() {
  group('IndexedDbBackend failed writes', () {
    var counter = 0;
    late IndexedDbBackend backend;
    late StorageBackend raw;
    late String databaseName;

    setUp(() async {
      databaseName = 'cellar_commit_${counter++}';
      backend = IndexedDbBackend(databaseName: databaseName);
      raw = backend;
      // Opening runs the one-time sweep, which opens transactions of its
      // own; do it before any patch is on, and wait for it to finish.
      await raw.exists('warm-up');
      await indexedDbBackendOpening(backend);
    });

    tearDown(() async {
      _restorePatches();
      await backend.deletePrefix('');
      await backend.dispose();
    });

    group('a write that does not commit is not reported as done', () {
      test('write', () async {
        _abortAtCommit();
        await expectLater(
          raw.write('k', _bytes(8)),
          throwsA(isA<WriteError>()),
        );
        _restorePatches();
        expect(await raw.exists('k'), isFalse);
      });

      test('write over an existing key keeps the old object', () async {
        await raw.write('k', _bytes(8));
        _abortAtCommit();
        await expectLater(
          raw.write('k', _bytes(16)),
          throwsA(isA<WriteError>()),
        );
        _restorePatches();
        expect(await raw.read('k'), _bytes(8));
      });

      test('replaceMetadata', () async {
        await raw.write(
          'k',
          _bytes(8),
          const WriteOptions(metadata: {'a': '1'}),
        );
        _abortAtCommit();
        await expectLater(
          raw.replaceMetadata('k', metadata: {'a': '2'}),
          throwsA(isA<WriteError>()),
        );
        _restorePatches();
        expect((await raw.head('k'))!.metadata, {'a': '1'});
      });

      test('copy', () async {
        await raw.write('src', _bytes(8));
        _abortAtCommit();
        await expectLater(raw.copy('src', 'dst'), throwsA(isA<WriteError>()));
        _restorePatches();
        expect(await raw.exists('dst'), isFalse);
        expect(await raw.read('src'), _bytes(8));
      });

      test('delete', () async {
        await raw.write('k', _bytes(8));
        _abortAtCommit();
        await expectLater(raw.delete('k'), throwsA(isA<WriteError>()));
        _restorePatches();
        expect(await raw.read('k'), _bytes(8));
      });

      test('deletePrefix', () async {
        for (final key in ['p/1', 'p/2', 'p/3']) {
          await raw.write(key, _bytes(8));
        }
        _abortAtCommit();
        await expectLater(raw.deletePrefix('p/'), throwsA(isA<WriteError>()));
        _restorePatches();
        for (final key in ['p/1', 'p/2', 'p/3']) {
          expect(await raw.exists(key), isTrue, reason: key);
        }
      });

      test('making a volume', () async {
        final volumes = backend.capabilities.volumes!;
        _abortAtCommit(onlyStore: 'reserved');
        await expectLater(volumes.create('db/a'), throwsA(isA<WriteError>()));
        _restorePatches();
        expect(await volumes.keys(''), isEmpty);
      });

      test('deleting a volume', () async {
        final volumes = backend.capabilities.volumes!;
        await volumes.create('db/a');
        _abortAtCommit(onlyStore: 'reserved');
        await expectLater(volumes.delete('db/a'), throwsA(isA<WriteError>()));
        _restorePatches();
        expect(await volumes.keys(''), ['db/a']);
        expect(await _storeKeys(databaseName, 'reserved'), [
          'commits',
          'format',
          'volumes/db/a',
        ]);
      });
    });

    group('a full store is typed', () {
      test('a volume copy into a full store is a StorageFullError', () async {
        final source = await backend.capabilities.volumes!.create(
          'db/a',
        ) as VolumeIndexedDb;
        await _seedDatabase(source.databaseName);
        final other = IndexedDbBackend(
          databaseName: 'cellar_commit_${counter++}',
        );
        addTearDown(() async {
          _restorePatches();
          await other.deletePrefix('');
          await other.dispose();
        });

        _throwOnPut('QuotaExceededError', onlyStore: 'records');
        await expectLater(
          backend.capabilities.volumes!.copyTo(
            'db/a',
            other.capabilities.volumes!,
            'db/copy',
          ),
          throwsA(
            isA<StorageFullError>().having((e) => e.key, 'key', 'db/copy'),
          ),
        );
      });

      test(
        'a QuotaExceededError thrown by put is a StorageFullError',
        () async {
          _throwOnPut('QuotaExceededError');
          await expectLater(
            raw.write('k', _bytes(8)),
            throwsA(isA<StorageFullError>().having((e) => e.key, 'key', 'k')),
          );
        },
      );

      test(
        'another DOMException thrown by put is a plain WriteError',
        () async {
          _throwOnPut('DataError');
          await expectLater(
            raw.write('k', _bytes(8)),
            throwsA(allOf(isA<WriteError>(), isNot(isA<StorageFullError>()))),
          );
        },
      );
    });

    group('a failure outside a write transaction is typed', () {
      Matcher readError(String key) => isA<ReadError>()
          .having((e) => e.key, 'key', key)
          .having(
            (e) => e.cause.toString(),
            'cause',
            contains('simulated read failure'),
          );

      test('read is a ReadError', () async {
        await raw.write('k', _bytes(8));
        _failRequests('get', onlyStore: 'objects');
        await expectLater(raw.read('k'), throwsA(readError('k')));
      });

      test('head is a ReadError', () async {
        await raw.write('k', _bytes(8));
        _failRequests('get', onlyStore: 'objects');
        await expectLater(raw.head('k'), throwsA(readError('k')));
      });

      test('readRange and readStream are ReadErrors', () async {
        await raw.write('k', _bytes(8));
        _failRequests('get', onlyStore: 'objects');
        await expectLater(
          raw.readRange('k', start: 0, length: 2),
          throwsA(readError('k')),
        );
        await expectLater(
          raw.readStream('k').toList(),
          throwsA(readError('k')),
        );
      });

      test('exists is a ReadError', () async {
        _failRequests('count', onlyStore: 'objects');
        await expectLater(raw.exists('k'), throwsA(readError('k')));
      });

      test('a listing is a ReadError naming the prefix', () async {
        // A listing reads its page with getAll (listPage), so the failure is
        // injected there (plan A8, group 5).
        _failRequests('getAll', onlyStore: 'objects');
        await expectLater(listAll(raw, 'p/'), throwsA(readError('p/')));
      });

      test('a volume lookup is a ReadError', () async {
        _failRequests('get', onlyStore: 'reserved');
        await expectLater(
          backend.capabilities.volumes!.size('db/a'),
          throwsA(readError('db/a')),
        );
      });

      test('a volume listing is a ReadError', () async {
        _failRequests('getAllKeys', onlyStore: 'reserved');
        await expectLater(
          backend.capabilities.volumes!.keys('db/'),
          throwsA(isA<ReadError>()),
        );
      });

      test('a failed read of a missing key is still a ReadError, never a '
          'ObjectNotFoundError', () async {
        _failRequests('get', onlyStore: 'objects');
        await expectLater(raw.read('missing'), throwsA(isA<ReadError>()));
      });

      test('a read through the backend is a ReadError', () async {
        await backend.write('k', _bytes(8));
        _failRequests('get', onlyStore: 'objects');
        await expectLater(backend.read('k'), throwsA(isA<ReadError>()));
        await expectLater(backend.head('k'), throwsA(isA<ReadError>()));
      });

      test('a refused deleteDatabase does not fail the delete of a volume, '
          'and its tombstone stays', () async {
        final volumes = backend.capabilities.volumes!;
        final volume = await volumes.create('db/a') as VolumeIndexedDb;
        _failRequests('deleteDatabase', className: 'IDBFactory');
        await volumes.delete('db/a');
        // The removal runs after `delete` returns, so the failure must stay in
        // force until the backend's own work has settled.
        await indexedDbBackendSettled(backend);
        _restorePatches();
        expect(await volumes.keys(''), isEmpty);
        expect(await _storeKeys(databaseName, 'reserved'), [
          'commits',
          'format',
          'volumes/.tombstone/${volume.databaseName}',
        ]);
      });

      test('a prefixed scope names the caller\'s key when materialize finds '
          'nothing', () async {
        final scope = StorageScope(backend, keyPrefix: 'user/u1');
        await expectLater(
          scope.materialize('missing'),
          throwsA(
            isA<ObjectNotFoundError>().having((e) => e.key, 'key', 'missing'),
          ),
        );
      });

      test('a closed connection is a ReadError', () async {
        final proto = _prototype('IDBDatabase');
        _patch(
          proto,
          'transaction',
          _throwingFunction(
            proto.getProperty<JSFunction>('transaction'.toJS),
            'InvalidStateError',
            null,
          ),
        );
        await expectLater(
          raw.read('k'),
          throwsA(
            isA<ReadError>()
                .having((e) => e.key, 'key', 'k')
                .having(
                  (e) => e.cause.toString(),
                  'cause',
                  startsWith('InvalidStateError'),
                ),
          ),
        );
      });
    });

    // A write that fails with an `InvalidStateError` after another write
    // failed may follow from that failure (Chrome closes the connections of
    // the origin after a backing-store error), so the error says what is
    // known: an earlier write failed. Once a write has committed, that failure
    // is forgotten.
    group('an InvalidStateError after an earlier failed write', () {
      void throwInvalidStateOnTransaction() {
        final proto = _prototype('IDBDatabase');
        final original = proto.getProperty<JSFunction>('transaction'.toJS);
        final factory = globalContext
            .getProperty<JSFunction>('Function'.toJS)
            .callAsConstructor<JSFunction>(
              'original'.toJS,
              'return function () {'
                      ' if (arguments.length > 1'
                      '     && arguments[1] === "readwrite") {'
                      '   throw new DOMException("simulated",'
                      '       "InvalidStateError"); }'
                      ' return original.apply(this, arguments); };'
                  .toJS,
            );
        _patch(
          proto,
          'transaction',
          factory.callAsFunction(null, original)! as JSFunction,
        );
      }

      Future<void> failOnePut() async {
        await raw.write('first', _bytes(8));
        _throwOnPut('DataError');
        await expectLater(
          raw.replaceMetadata('first', metadata: {'a': '1'}),
          throwsA(isA<WriteError>()),
        );
        _restorePatches();
      }

      test('names the earlier failure as a possible cause', () async {
        await failOnePut();
        throwInvalidStateOnTransaction();

        await expectLater(
          raw.write('second', _bytes(8)),
          throwsA(
            isA<WriteError>()
                .having((e) => e.key, 'key', 'second')
                .having(
                  (e) => '${e.cause}',
                  'cause',
                  allOf(
                    contains('earlier write failed'),
                    contains('DataError'),
                    contains('might follow'),
                    contains('InvalidStateError'),
                    isNot(contains('closed')),
                  ),
                ),
          ),
        );
      });

      test(
        'does not mention the earlier failure once a write committed',
        () async {
          await failOnePut();
          await raw.write('committed', _bytes(8));
          throwInvalidStateOnTransaction();

          await expectLater(
            raw.write('second', _bytes(8)),
            throwsA(
              isA<WriteError>().having(
                (e) => '${e.cause}',
                'cause',
                allOf(
                  startsWith('InvalidStateError'),
                  isNot(contains('DataError')),
                  isNot(contains('earlier')),
                ),
              ),
            ),
          );
        },
      );

      test('an InvalidStateError with no earlier failure is reported as it '
          'is', () async {
        throwInvalidStateOnTransaction();

        await expectLater(
          raw.write('second', _bytes(8)),
          throwsA(
            isA<WriteError>().having(
              (e) => '${e.cause}',
              'cause',
              startsWith('InvalidStateError'),
            ),
          ),
        );
      });
    });

    // A callback of a request that throws must settle the call that waits on
    // it, with a typed error, never leave it pending.
    group('a callback that throws settles its call', () {
      final patience = t(10);

      test('head of a damaged record is a CorruptedObjectError, and a listing '
          'over it ends', () async {
        await raw.write('good', _bytes(4));
        await _putRecord(
          databaseName,
          'objects',
          'bad',
          _recordWithBody(42.toJS),
        );
        await expectLater(
          _orHang(raw.head('bad'), 'head'),
          throwsA(
            isA<CorruptedObjectError>().having((e) => e.key, 'key', 'bad'),
          ),
        );
        final page = await _orHang(raw.listPage('', limit: 9), 'listPage');
        expect(page.entries.map((entry) => entry.key), ['bad', 'good']);
      }, timeout: patience);

      // Safari never sends the abort event of a transaction whose connection is
      // closed before the event is due, as a dispose or another tab's upgrade
      // closes it.
      for (final placed in [false, true]) {
        test('a write that fails ${placed ? 'after' : 'before'} its first '
            'request ends when its connection closes at once', () async {
          final name = '${databaseName}_closing';
          final opened = Completer<web.IDBDatabase>();
          final request = web.window.indexedDB.open(name);
          request.onupgradeneeded = ((web.Event _) {
            (request.result as web.IDBDatabase).createObjectStore('parts');
          }).toJS;
          request.onsuccess = ((web.Event _) {
            opened.complete(request.result as web.IDBDatabase);
          }).toJS;
          final db = await opened.future;
          connectionOpened(name, db, onVersionChange: () {});
          final write = commit<void>(
            mayChangeOverForTests(db),
            ['parts'],
            'k',
            (tx) {
              if (placed) tx.store('parts').put('x'.toJS, 'p'.toJS);
              tx.fail(StateError('the body failed'));
            },
            durability: Durability.relaxed,
            failed: (key, failure) => WriteError(key, cause: failure),
          );
          connectionClosed(db);
          await expectLater(_orHang(write, 'the write'), throwsStateError);
          await _orHang(awaitClosedConnections(name), 'the connection goes');
          await _orHang(_deleted(name), 'the database is deleted');
        }, timeout: patience);
      }

      test('read of that record is a CorruptedObjectError', () async {
        await _putRecord(
          databaseName,
          'objects',
          'bad',
          _recordWithBody(42.toJS),
        );
        await expectLater(
          _orHang(raw.read('bad'), 'read'),
          throwsA(isA<CorruptedObjectError>()),
        );
      }, timeout: patience);

      test('head of that record is a CorruptedObjectError', () async {
        await _putRecord(
          databaseName,
          'objects',
          'bad',
          _recordWithBody(42.toJS),
        );
        await expectLater(
          _orHang(raw.head('bad'), 'head'),
          throwsA(isA<CorruptedObjectError>()),
        );
      }, timeout: patience);

      test('at of a damaged volume registry record is a '
          'CorruptedObjectError', () async {
        await _putRecord(databaseName, 'reserved', 'volumes/db/a', JSObject());
        await expectLater(
          _orHang(backend.capabilities.volumes!.create('db/a'), 'create'),
          throwsA(
            isA<CorruptedObjectError>().having((e) => e.key, 'key', 'db/a'),
          ),
        );
      }, timeout: patience);

      test(
        'a JS error thrown by a listing\'s page read is a ReadError',
        () async {
          await raw.write('a', _bytes(4));
          await raw.write('b', _bytes(4));
          _patch(
            _prototype('IDBObjectStore'),
            'getAll',
            _throwingFunction(
              _prototype('IDBObjectStore')
                  .getProperty<JSFunction>('getAll'.toJS),
              'InvalidStateError',
              null,
            ),
          );
          await expectLater(
            _orHang(listAll(raw, ''), 'list'),
            throwsA(
              isA<ReadError>()
                  .having((e) => e.key, 'key', '')
                  .having(
                    (e) => e.cause.toString(),
                    'cause',
                    startsWith('InvalidStateError'),
                  ),
            ),
          );
        },
        timeout: patience,
      );

      test(
        'a JS error thrown while a database is created settles the open',
        () async {
          final fresh = IndexedDbBackend(
            databaseName: 'cellar_commit_${counter++}',
          );
          addTearDown(() async {
            _restorePatches();
            await fresh.deletePrefix('');
            await fresh.dispose();
          });
          _patch(
            _prototype('IDBDatabase'),
            'createObjectStore',
            _throwingFunction(
              _prototype('IDBDatabase')
                  .getProperty<JSFunction>('createObjectStore'.toJS),
              'ConstraintError',
              null,
            ),
          );
          await expectLater(
            _orHang(fresh.exists('k'), 'open'),
            throwsA(
              isA<StoreOpenError>()
                  .having((e) => e.key, 'key', 'k')
                  .having((e) => e.causeName, 'causeName', 'ConstraintError'),
            ),
          );
        },
        timeout: patience,
      );
    });

    group('one transaction', () {
      test('copy writes its part and its record, each in one read-write '
          'transaction', () async {
        await raw.write('src', _bytes(8));
        final opened = _recordTransactions();
        await raw.copy('src', 'dst');
        final writes = opened.where((t) => t.mode == 'readwrite').toList();
        expect(writes.map((t) => t.stores), [
          ['parts'],
          ['objects', 'parts', 'reserved'],
        ]);
      });

      test(
        'copy of a volume reads every store in one read-only transaction',
        () async {
          final volumes = backend.capabilities.volumes!;
          final source = await volumes.create('db/src') as VolumeIndexedDb;
          await _addStoreWithRows(source.databaseName, 'second');
          final opened = _recordTransactions();

          await volumes.copyTo('db/src', volumes, 'db/dst');

          expect(
            opened.where(
              (t) =>
                  t.mode == 'readonly' &&
                  t.stores.contains('second') &&
                  t.stores.length == 1,
            ),
            isEmpty,
            reason: 'a store read on its own: the copy is not one snapshot',
          );
        },
      );

      test(
        'replaceMetadata opens one read-write transaction and no other',
        () async {
          await raw.write('k', _bytes(8));
          final opened = _recordTransactions();
          await raw.replaceMetadata('k', metadata: {'a': '1'});
          final writes = opened.where((t) => t.mode == 'readwrite').toList();
          expect(writes, hasLength(1));
          expect(writes.single.stores, ['objects', 'reserved']);
        },
      );
    });

    group('the store over the browser', () {
      const chunkSize = 64 * 1024;
      final threeChunks = _bytes(chunkSize * 3 - 100);
      final fiveChunks = _bytes(chunkSize * 5 - 100);

      Future<List<String>> storedKeys() async => [
        ...await rawObjectKeys(databaseName),
        for (final row in await rawPartRows(databaseName))
          '${row[0]}__g${row[1]}__c${row[2]}',
      ];

      test('a listing opens no value cursor and reads no part', () async {
        await backend.write('a', threeChunks);
        await backend.write('b', fiveChunks);
        final cursors = _recordStoreCalls('openCursor');
        final gets = _recordStoreCalls('get');
        final valueReads = _recordStoreCalls('getAll');
        final keyReads = _recordStoreCalls('getAllKeys');

        final listed = await backend.list('');

        expect(listed.map((i) => i.key).toSet(), {'a', 'b'});
        expect(cursors.where((c) => c.store == 'parts'), isEmpty);
        expect(gets.where((c) => c.store == 'parts'), isEmpty);
        expect(valueReads.where((c) => c.store == 'parts'), isEmpty);
        expect(keyReads.where((c) => c.store == 'parts'), isEmpty);
        expect(valueReads.where((c) => c.store == 'objects'), hasLength(1));
        expect(keyReads.where((c) => c.store == 'objects'), hasLength(1));
        expect(gets.where((c) => c.store == 'objects'), isEmpty);
      });

      test('a raw page with information reads its records once: one getAll, no '
          'get', () async {
        await raw.write('a', _bytes(8));
        await raw.write('b', _bytes(8));
        final gets = _recordStoreCalls('get');
        final valueReads = _recordStoreCalls('getAll');

        final page = await raw.listPage('', limit: 10, withInfo: true);

        expect(page.entries.map((entry) => entry.key), ['a', 'b']);
        // Two records, each parsed once from the one getAll of the page.
        expect(page.entries.map((entry) => entry.info?.key), ['a', 'b']);
        expect(
          valueReads.where((call) => call.store == 'objects'),
          hasLength(1),
        );
        expect(gets.where((call) => call.store == 'objects'), isEmpty);
        _restorePatches();
      });

      test('a page of 10 records opens no value cursor, reads no part and '
          'reads each record it returns once', () async {
        final many = IndexedDbBackend(
          databaseName: 'cellar_commit_page_${counter++}',
        );
        try {
          for (var i = 0; i < 100; i++) {
            await many.write('o${'$i'.padLeft(3, '0')}', _bytes(350));
          }
          final cursors = _recordStoreCalls('openCursor');
          final gets = _recordStoreCalls('get');
          final valueReads = _recordStoreCalls('getAll');
          final keyReads = _recordStoreCalls('getAllKeys');

          final page = await many.listPage('', limit: 10);

          expect(page.entries.map((entry) => entry.key), [
            for (var i = 0; i < 10; i++) 'o${'$i'.padLeft(3, '0')}',
          ]);
          expect(
            page.entries.map((entry) => entry.storedBytes),
            List.filled(10, 350),
          );
          expect(page.cursor, isNotNull);
          expect(cursors.where((call) => call.store == 'parts'), isEmpty);
          expect(valueReads.where((call) => call.store == 'parts'), isEmpty);
          expect(keyReads.where((call) => call.store == 'parts'), isEmpty);
          expect(
            keyReads.where((call) => call.store == 'objects'),
            hasLength(1),
          );
          expect(
            valueReads.where((call) => call.store == 'objects'),
            hasLength(1),
          );
          expect(gets.where((call) => call.store == 'objects'), isEmpty);
          _restorePatches();

          // The whole walk returns each object once, at the same cost per
          // page.
          final seen = <String>[];
          String? next;
          do {
            final more = await many.listPage('', cursor: next, limit: 10);
            seen.addAll(more.entries.map((entry) => entry.key));
            next = more.cursor;
          } while (next != null);
          expect(seen, [
            for (var i = 0; i < 100; i++) 'o${'$i'.padLeft(3, '0')}',
          ]);
        } finally {
          _restorePatches();
          await many.deletePrefix('');
          await many.dispose();
        }
      });

      test('a buffered write commits its part and its record, each in one '
          'read-write transaction', () async {
        final opened = _recordTransactions();

        await backend.write('k', threeChunks);

        final writes = opened.where((t) => t.mode == 'readwrite').toList();
        expect(writes.map((t) => t.stores), [
          ['parts'],
          ['objects', 'parts', 'reserved'],
        ]);
      });

      group('a move', () {
        test(
          'puts the part under the destination, then commits the record '
          'and the removal of the source in one read-write transaction',
          () async {
            await backend.write('a', threeChunks);
            final source = (await rawObjectRecord(databaseName, 'a'))!;
            final sourceGen = source['generation']! as String;
            final opened = _recordTransactions();
            // The key of a put is its second argument; a part key is an array.
            final puts = _recordStoreCalls('put', keyIndex: 1);
            final deletes = _recordStoreCalls('delete');

            await backend.capabilities.mover!.move('a', 'b');

            final destRecord = (await rawObjectRecord(databaseName, 'b'))!;
            final dest = destRecord['generation']! as String;
            expect(puts.where((call) => call.store == 'parts'), hasLength(1));
            expect(
              [
                for (final call in puts)
                  if (call.store == 'objects') call.key,
              ],
              ['b'],
            );
            expect(
              [
                for (final call in puts)
                  if (call.store == 'reserved') call.key,
              ],
              // The number of commits, raised in the commit's transaction.
              ['commits'],
            );
            expect([for (final call in deletes) call.key], ['a', null]);
            // One transaction for the part put, the commit, and the sweep of
            // the source generation; the sweep rechecks the record and the
            // `kept/<generation>` row, and deletes the parts in that one
            // transaction.
            final writes = opened.where((t) => t.mode == 'readwrite').toList();
            expect(writes.map((t) => t.stores), [
              ['parts'],
              ['objects', 'parts', 'reserved'],
              ['objects', 'parts', 'reserved'],
            ]);
            expect(await backend.read('b'), threeChunks);
            expect(
              await storedKeys(),
              unorderedEquals(['b', 'b__g${dest}__c0']),
            );
            expect(sourceGen, isNot(dest));
          },
        );

        test(
          'a commit that aborts leaves the source whole and no object at '
          'the destination, and the sweep removes the parts it copied',
          () async {
            await backend.write('a', threeChunks);
            final source = (await rawObjectRecord(databaseName, 'a'))!;
            final sourceGen = source['generation']! as String;
            _abortAtCommit(commitKeySuffix: 'b');

            await expectLater(
              backend.capabilities.mover!.move('a', 'b'),
              throwsA(isA<WriteError>()),
            );
            _restorePatches();

            expect(await backend.read('a'), threeChunks);
            expect(await backend.exists('b'), isFalse);
            final sourceRecords = unorderedEquals([
              'a',
              'a__g${sourceGen}__c0',
            ]);
            // The lost connection took the cleanup with the commit: the copied
            // parts are garbage, named by no record.
            expect(
              (await storedKeys()).where((k) => k.startsWith('b')),
              isNotEmpty,
            );

            await backend.capabilities.leftovers!.sweep();

            expect(await storedKeys(), sourceRecords);
          },
        );
      });

      group('looking for an object under a key', () {
        test('looks under the key with one key cursor and stops at the first '
            'object', () async {
          await backend.write('a/x', _bytes(1));
          final keyReads = _recordStoreCalls('getAllKeys');
          final cursors = _recordStoreCalls('openKeyCursor');
          final steps = _countCursorSteps();

          await expectLater(
            backend.write('a', _bytes(8)),
            throwsA(
              isA<KeyConflictError>()
                  .having((e) => e.key, 'key', 'a')
                  .having((e) => e.conflictsWith, 'conflictsWith', 'a/x'),
            ),
          );

          // No key list of the objects store: the look under the key is a
          // key cursor, and it stops at the first object's key.
          expect(keyReads.where((call) => call.store == 'objects'), isEmpty);
          expect(
            cursors.where((call) => call.store == 'objects'),
            hasLength(1),
          );
          expect(steps(), 0);
        });

        test('part rows with no record are not a conflict', () async {
          await rawPutPart(
            databaseName,
            'b/x',
            '0123456789abcdef',
            0,
            _bytes(8),
          );

          await backend.write('b', _bytes(8));

          expect(await backend.read('b'), _bytes(8));
        });
      });

      test('a delete removes its record in one read-write transaction and '
          'its parts in the sweep', () async {
        await backend.write('k', threeChunks);
        final opened = _recordTransactions();

        await backend.delete('k');

        final writes = opened.where((t) => t.mode == 'readwrite').toList();
        expect(writes.map((t) => t.stores), [
          ['objects', 'reserved'],
          ['objects', 'parts', 'reserved'],
        ]);
        expect(await storedKeys(), isEmpty);
      });

      test('a metadata change commits in one read-write transaction', () async {
        await backend.write('k', threeChunks);
        final opened = _recordTransactions();

        await backend.replaceMetadata('k', metadata: {'a': '1'});

        final writes = opened.where((t) => t.mode == 'readwrite').toList();
        expect(writes, hasLength(1));
        expect(writes.single.stores, ['objects', 'reserved']);
      });

      test('a streamed write opens one transaction per part and one to '
          'commit', () async {
        final opened = _recordTransactions();

        await backend.writeStream('k', Stream.value(threeChunks));

        final writes = opened.where((t) => t.mode == 'readwrite').toList();
        expect(writes.map((t) => t.stores), [
          ['parts'],
          ['objects', 'parts', 'reserved'],
        ]);
      });

      group('a record holds exactly its own bytes', () {
        // A typed-array view is stored with its whole underlying buffer, so
        // a part written from a view of a larger buffer is as big as that
        // buffer unless only the view is stored.
        late IndexedDbBackend small;
        late String smallName;

        setUp(() async {
          smallName = 'cellar_commit_${counter++}';
          small = IndexedDbBackend(databaseName: smallName);
          await small.exists('warm-up');
        });

        tearDown(() async {
          await small.deletePrefix('');
          await small.dispose();
        });

        test('after a buffered write', () async {
          await small.write('k', _bytes(380));
          final record = (await rawObjectRecord(smallName, 'k'))!;
          final generation = record['generation']! as String;

          expect(await rawPartSizes(smallName, 'k', generation), [380]);
          expect(await small.read('k'), _bytes(380));
        });

        test('after a streamed write', () async {
          await small.writeStream('k', Stream.value(_bytes(380)));
          final record = (await rawObjectRecord(smallName, 'k'))!;
          final generation = record['generation']! as String;

          expect(await rawPartSizes(smallName, 'k', generation), [380]);
        });

        test('for a view of a larger buffer handed to the backend', () async {
          final big = _bytes(500);

          await small.write('v', Uint8List.sublistView(big, 100, 150));

          final record = (await rawObjectRecord(smallName, 'v'))!;
          expect(
            await rawPartSizes(smallName, 'v', record['generation']! as String),
            [50],
          );
          expect(await small.read('v'), big.sublist(100, 150));
        });
      });

      test('deletePrefix on a prefix that ends inside a key leaves the shorter '
          'key whole and no volume', () async {
        await backend.write('a', fiveChunks);
        await backend.write('a__gallery', threeChunks);
        await backend.capabilities.volumes!.create('a__gdb');

        await backend.deletePrefix('a__g');

        expect(await backend.read('a'), fiveChunks);
        expect(await backend.exists('a__gallery'), isFalse);
        expect(await backend.capabilities.volumes!.keys(''), ['a__gdb']);
      });

      test('a metadata change keeps the written time', () async {
        await backend.write('k', threeChunks);
        final before = (await backend.head('k'))!.lastModified;
        await clockMovesOn(
          const Duration(milliseconds: 50),
          so: 'the written time can differ from the metadata change time',
        );

        await backend.replaceMetadata('k', metadata: {'a': '1'});

        expect((await backend.head('k'))!.lastModified, before);
      });

      test('a write that does not commit leaves the old object and no record '
          'of the new one', () async {
        await backend.write('k', fiveChunks);
        final before = await storedKeys();
        _abortAtCommit(commitKeySuffix: 'k');

        await expectLater(
          backend.write('k', threeChunks),
          throwsA(isA<WriteError>()),
        );
        _restorePatches();

        expect(await backend.read('k'), fiveChunks);
        await backend.capabilities.leftovers!.sweep();
        expect(await storedKeys(), unorderedEquals(before));
      });

      test(
        'a streamed write that does not commit leaves the old object',
        () async {
          await backend.write('k', fiveChunks);
          _abortAtCommit(commitKeySuffix: 'k');

          await expectLater(
            backend.writeStream('k', Stream.value(threeChunks)),
            throwsA(isA<WriteError>()),
          );
          _restorePatches();

          expect(await backend.read('k'), fiveChunks);
          await backend.write('k', _bytes(10));
          await backend.capabilities.leftovers!.sweep();
          final record = (await rawObjectRecord(databaseName, 'k'))!;
          final generation = record['generation']! as String;
          expect(
            await storedKeys(),
            unorderedEquals(['k', 'k__g${generation}__c0']),
          );
        },
      );
    });

    group('durability reaches the browser', () {
      for (final level in Durability.values) {
        test(
          '${level.name} opens write transactions as ${level.name}',
          () async {
            final leveled = IndexedDbBackend(
              databaseName: 'cellar_commit_${counter++}',
              durability: level,
            );
            addTearDown(() async {
              _restorePatches();
              await leveled.deletePrefix('');
              await leveled.dispose();
            });
            await leveled.exists('warm-up');
            await indexedDbBackendOpening(leveled);

            final opened = _recordTransactions();
            await leveled.write('k', _bytes(8));
            await leveled.delete('k');

            final writes = opened.where((t) => t.mode == 'readwrite').toList();
            expect(writes, hasLength(4));
            expect(writes.map((t) => t.durability), everyElement(level.name));
          },
        );
      }
    });

    group('mapReadFailure', () {
      test('a DOMException is a ReadError carrying its name and message', () {
        final error = mapReadFailure(
          'a/b',
          web.DOMException('bad read', 'UnknownError'),
        );
        expect(error.key, 'a/b');
        expect(error.cause, 'UnknownError: bad read');
      });

      test('a Dart error, a bare string and null are ReadErrors', () {
        final dartError = StateError('x');
        expect(mapReadFailure('k', dartError).cause, same(dartError));
        for (final failure in <Object?>['x', null]) {
          expect(mapReadFailure('k', failure).cause, failure);
        }
      });
    });

    group('mapWriteFailure', () {
      test('a DOMException named QuotaExceededError is a full store', () {
        final error = mapWriteFailure(
          'a/b',
          web.DOMException('no room', 'QuotaExceededError'),
        );
        expect(error, isA<StorageFullError>());
        expect(error.key, 'a/b');
        expect(error.cause, 'QuotaExceededError: no room');
      });

      test('a JS Error whose name is QuotaExceededError is a full store', () {
        final error = mapWriteFailure(
          'a/b',
          _jsError('QuotaExceededError', 'full'),
        );
        expect(error, isA<StorageFullError>());
        expect(error.cause, 'QuotaExceededError: full');
      });

      test('a plain object with that name is a full store', () {
        final object = JSObject()
          ..setProperty('name'.toJS, 'QuotaExceededError'.toJS);
        expect(mapWriteFailure('a/b', object), isA<StorageFullError>());
      });

      test('another DOMException is a WriteError, not a full store', () {
        final error = mapWriteFailure(
          'a/b',
          web.DOMException('bad', 'ConstraintError'),
        );
        expect(error, isNot(isA<StorageFullError>()));
        expect(error.key, 'a/b');
        expect(error.cause, 'ConstraintError: bad');
      });

      test('a name of another case or type is not a full store', () {
        final lower = JSObject()
          ..setProperty('name'.toJS, 'quotaexceedederror'.toJS);
        final number = JSObject()..setProperty('name'.toJS, 22.toJS);
        for (final failure in <Object?>[lower, number, JSObject()]) {
          expect(mapWriteFailure('k', failure), isNot(isA<StorageFullError>()));
        }
      });

      test('a Dart error, a bare string and null are WriteErrors', () {
        final dartError = StateError('x');
        expect(mapWriteFailure('k', dartError).cause, same(dartError));
        for (final failure in <Object?>['QuotaExceededError', null]) {
          final error = mapWriteFailure('k', failure);
          expect(error, isNot(isA<StorageFullError>()));
          expect(error.cause, failure);
        }
      });
    });
  });
}
