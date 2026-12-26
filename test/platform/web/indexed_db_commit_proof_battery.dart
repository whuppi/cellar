/// A commit names only parts that the store holds: writes, copies and moves
/// whose connection, database or parts go away before the commit. Invoked ONLY
/// by the web suite.
library;

import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/src/backends/indexed_db/format/old_objects_engine.dart'
    show debugBeforeDrain, debugBeforeOldMoveCommit;
import 'package:cellar/src/backends/indexed_db/indexed_db_backend_web.dart'
    show indexedDbBackendSettled;
import 'package:test/test.dart';
import 'package:web/web.dart' as web;

import '../../harness/timeouts.dart';
import 'indexed_db_helpers.dart';

const _partBytes = 4 * 1024 * 1024;

var _databases = 0;

/// Makes every open connection to [name] close, as another tab does whose
/// repair takes the next version. The upgrade changes nothing and commits:
/// Chrome 158 loses the page's IndexedDB when an upgrade is aborted while an
/// open with no version waits, and the backend's next open may be that one.
Future<void> _closeConnections(String name) async {
  final done = Completer<void>();
  final version = await _versionOf(name);
  final request = web.window.indexedDB.open(name, version + 1);
  request.onerror = ((web.Event _) {
    done.completeError(StateError('the upgrade failed'));
  }).toJS;
  request.onsuccess = ((web.Event _) {
    (request.result as web.IDBDatabase).close();
    done.complete();
  }).toJS;
  await done.future;
}

/// The version of the database [name], from an open that names none. Its
/// connection is closed before the answer, or it would block the upgrade that
/// the answer is for.
Future<int> _versionOf(String name) {
  final opened = Completer<int>();
  final request = web.window.indexedDB.open(name);
  request.onsuccess = ((web.Event _) {
    final db = request.result as web.IDBDatabase;
    final version = db.version;
    db.close();
    opened.complete(version);
  }).toJS;
  request.onerror = ((web.Event _) {
    opened.completeError(StateError('the open of $name failed'));
  }).toJS;
  return opened.future;
}

Uint8List _body(int length) {
  final out = Uint8List(length);
  for (var i = 0; i < length; i++) {
    out[i] = (i * 31 + (i >> 12)) & 0xff;
  }
  return out;
}

/// What happens to the store right after one part of a new object was put.
enum _Fault {
  /// The connection closes, as it does when a newer build asks for the store,
  /// and the store stays as it is.
  closed,

  /// The connection closes and the database is deleted.
  deleted,

  /// The part's row is deleted, on the connection that goes on.
  lost,
}

JSObject get _objectStoreClass => globalContext
    .getProperty<JSObject>('IDBObjectStore'.toJS)
    .getProperty<JSObject>('prototype'.toJS);

/// Runs [fault] once, after the put of part [index] of a generation of [key]
/// in the database [name]. The answer says whether it ran.
bool Function() _afterPart(String name, String key, int index, _Fault fault) {
  final original = _objectStoreClass.getProperty<JSFunction>('put'.toJS);
  var ran = false;
  void hook(web.IDBObjectStore store, JSAny? id) {
    if (ran || store.name != 'parts' || store.transaction.db.name != name) {
      return;
    }
    final part = (id! as JSArray<JSAny?>).toDart;
    if ((part[0]! as JSString).toDart != key) return;
    if ((part[2]! as JSNumber).toDartInt != index) return;
    ran = true;
    switch (fault) {
      case _Fault.closed:
        store.transaction.db.dispatchEvent(web.Event('versionchange'));
      case _Fault.deleted:
        store.transaction.db.dispatchEvent(web.Event('versionchange'));
        web.window.indexedDB.deleteDatabase(name);
      case _Fault.lost:
        store.delete(id);
    }
  }

  final factory = globalContext
      .getProperty<JSFunction>('Function'.toJS)
      .callAsConstructor<JSFunction>(
        'original'.toJS,
        'hook'.toJS,
        'return function (value, key) {'
                ' const request = original.apply(this, arguments);'
                ' hook(this, key);'
                ' return request; };'
            .toJS,
      );
  _objectStoreClass.setProperty(
    'put'.toJS,
    factory.callAsFunction(null, original, hook.toJS),
  );
  addTearDown(() => _objectStoreClass.setProperty('put'.toJS, original));
  return () => ran;
}

Matcher _writeError(String cause) =>
    isA<WriteError>().having((e) => '${e.cause}', 'cause', cause);

const _storeDeleted = 'the store was deleted while the object was written';

const _partsRemoved =
    'the parts of the object were removed before it was committed';

/// A way to commit a record of `k` that names the two parts of a new
/// generation: `prepare` makes what it starts from, `act` runs it.
typedef _Path = ({
  String label,
  bool fromOld,

  /// The part after which the connection closes: the last one where the body
  /// is read on the connection that closes.
  int closesAfter,

  /// What the caller gets when the database is deleted under it.
  Matcher onDeleted,
  Future<void> Function(IndexedDbBackend backend, Uint8List body) prepare,
  Future<void> Function(IndexedDbBackend backend, Uint8List body) act,
});

final _paths = <_Path>[
  (
    label: 'a streamed write',
    fromOld: false,
    closesAfter: 0,
    onDeleted: _writeError(_storeDeleted),
    prepare: (_, _) async {},
    act: (backend, body) => backend.writeStream('k', Stream.value(body)),
  ),
  (
    label: 'a copy',
    fromOld: false,
    closesAfter: 0,
    onDeleted: _writeError(_storeDeleted),
    prepare: (backend, body) => backend.write('from', body),
    act: (backend, _) => backend.copy('from', 'k'),
  ),
  (
    label: 'a move',
    fromOld: false,
    closesAfter: 0,
    // The source went with the database, and a move says so first.
    onDeleted: isA<ObjectNotFoundError>(),
    prepare: (backend, body) => backend.write('from', body),
    act: (backend, _) => backend.capabilities.mover!.move('from', 'k'),
  ),
  (
    label: 'a copy of an old object',
    fromOld: true,
    closesAfter: 1,
    onDeleted: _writeError(_storeDeleted),
    prepare: (_, _) async {},
    act: (backend, _) => backend.copy('from', 'k'),
  ),
];
void runIndexedDbCommitProofBattery() {
  group('IndexedDbBackend commit proof', () {
    late String name;
    late IndexedDbBackend backend;

    setUp(() {
      name = 'cellar_commit_proof_${_databases++}';
      backend = IndexedDbBackend(databaseName: name);
      addTearDown(backend.dispose);
    });

    test('a streamed write whose connection is closed between two parts '
        'commits on the next one and reads back whole', () async {
      final body = _body(_partBytes + 1000);
      Stream<List<int>> source() async* {
        yield Uint8List.sublistView(body, 0, _partBytes);
        expect(await rawPartRows(name), hasLength(1));
        await _closeConnections(name);
        yield Uint8List.sublistView(body, _partBytes);
      }

      await backend.writeStream('k', source());

      expect(await backend.read('k'), body);
      await expectIndexedDbNoResidue(name);
    }, timeout: t(20));

    final body = _body(_partBytes + 1000);
    final before = Uint8List.fromList([7, 7]);

    for (final path in _paths) {
      /// Opens a store with an object at `k` and what [path] starts from.
      Future<void> open() async {
        if (path.fromOld) {
          // The drain waits until the test ends: the object is still old.
          final drainGo = Completer<void>();
          debugBeforeDrain = () => drainGo.future;
          addTearDown(() {
            debugBeforeDrain = null;
            drainGo.complete();
          });
          await makeOldStore(name);
          await plantOldChunkedObject(
            name,
            'from',
            body,
            chunkSize: 1024 * 1024,
          );
        }
        await backend.write('k', before);
        await path.prepare(backend, body);
      }

      test('${path.label} whose connection closes under it commits and '
          'reads back whole', () async {
        await open();
        final ran = _afterPart(name, 'k', path.closesAfter, _Fault.closed);

        await path.act(backend, body);

        expect(ran(), isTrue);
        expect(await backend.read('k'), body);
        await expectIndexedDbNoResidue(name);
      }, timeout: t(20));

      test('${path.label} whose database is deleted under it fails, '
          'and no record stands', () async {
        await open();
        final ran = _afterPart(name, 'k', path.closesAfter, _Fault.deleted);

        await expectLater(path.act(backend, body), throwsA(path.onDeleted));

        expect(ran(), isTrue);
        expect(await rawObjectKeys(name), isEmpty);
        await expectIndexedDbNoResidue(name);
      }, timeout: t(20));

      test('${path.label} whose first part is gone before the commit fails, '
          'and the key keeps its object', () async {
        await open();
        final ran = _afterPart(name, 'k', 0, _Fault.lost);

        await expectLater(
          path.act(backend, body),
          throwsA(_writeError(_partsRemoved)),
        );

        expect(ran(), isTrue);
        expect(await backend.read('k'), before);
        if (path.label != 'a streamed write') {
          expect(await backend.read('from'), body);
        }
        await expectIndexedDbNoResidue(name);
      }, timeout: t(20));
    }

    Future<bool> drainWith(int index, _Fault fault) async {
      await makeOldStore(name);
      await plantOldChunkedObject(name, 'k', body, chunkSize: 1024 * 1024);
      final ran = _afterPart(name, 'k', index, fault);
      await backend.exists('other');
      await indexedDbBackendSettled(backend);
      return ran();
    }

    test('the move of an old object whose connection closes before the commit '
        'commits, and the object reads back whole', () async {
      expect(await drainWith(1, _Fault.closed), isTrue);

      expect(await rawObjectKeys(name), ['k']);
      expect(await backend.read('k'), body);
      await expectIndexedDbNoResidue(name);
    }, timeout: t(20));

    test('the move of an old object whose connection closes while its body is '
        'read stops: the object stays old and reads whole', () async {
      expect(await drainWith(0, _Fault.closed), isTrue);

      expect(await rawObjectKeys(name), isEmpty);
      expect(await backend.read('k'), body);
      await expectIndexedDbNoResidue(name);
    }, timeout: t(20));

    test('the move of an old object whose database is deleted under it leaves '
        'no record', () async {
      expect(await drainWith(1, _Fault.deleted), isTrue);

      expect(await backend.exists('k'), isFalse);
      expect(await rawObjectKeys(name), isEmpty);
      await expectIndexedDbNoResidue(name);
    }, timeout: t(20));

    test('the move of an old object whose part is gone after its read-back '
        'commits nothing: the object stays old and reads whole', () async {
      await makeOldStore(name);
      await plantOldChunkedObject(name, 'k', body, chunkSize: 1024 * 1024);
      debugBeforeOldMoveCommit = (key) async {
        debugBeforeOldMoveCommit = null;
        final [first, _] = await rawPartRows(name);
        await rawDeletePart(name, 'k', first[1]! as String, 0);
      };
      addTearDown(() => debugBeforeOldMoveCommit = null);

      await backend.exists('other');
      await indexedDbBackendSettled(backend);

      expect(debugBeforeOldMoveCommit, isNull);
      expect(await rawObjectKeys(name), isEmpty);
      expect(await backend.read('k'), body);
      await expectIndexedDbNoResidue(name);
    }, timeout: t(20));

    test('a copy of an old object whose connection closes while its body is '
        'read is a ReadError, and the key keeps its object', () async {
      final drainGo = Completer<void>();
      debugBeforeDrain = () => drainGo.future;
      addTearDown(() {
        debugBeforeDrain = null;
        drainGo.complete();
      });
      await makeOldStore(name);
      await plantOldChunkedObject(name, 'from', body, chunkSize: 1024 * 1024);
      await backend.write('k', before);
      _afterPart(name, 'k', 0, _Fault.closed);

      await expectLater(
        backend.copy('from', 'k'),
        throwsA(isA<ReadError>().having((e) => e.key, 'key', 'from')),
      );

      expect(await backend.read('k'), before);
      await expectIndexedDbNoResidue(name);
      await backend.copy('from', 'k');
      expect(await backend.read('k'), body);
    }, timeout: t(20));
  });
}
