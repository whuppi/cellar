/// Volumes on IndexedDB: a database cellar names for the key, registered in a
/// store no object operation reads, deleted by tombstone so that no call waits
/// for an engine. Browser-only; invoked ONLY by the web runner.
library;

import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import 'package:cellar/cellar.dart';
import 'package:cellar/cellar_lowlevel.dart' show IndexedDbBackend, VolumeHost;
import 'package:test/test.dart';
import 'package:web/web.dart' as web;

const _bound = Duration(seconds: 10);

var _databases = 0;

web.IDBFactory get _factory => web.window.self.indexedDB;

Future<List<String>> _databaseNames() async {
  final infos = await _factory.databases().toDart;
  return [for (final info in infos.toDart) info.name];
}

/// What an engine does: creates the database [name] with one store, puts
/// [bytes] bytes in it, and leaves the connection open, as an engine does.
/// The connection does not close on a version change, so a delete of the
/// database waits for it.
Future<web.IDBDatabase> _engineOpens(String name, {int bytes = 10}) async {
  final opened = Completer<web.IDBDatabase>();
  final request = _factory.open(name, 1);
  request.onupgradeneeded = (web.IDBVersionChangeEvent event) {
    (request.result as web.IDBDatabase).createObjectStore('records');
  }.toJS;
  request.onsuccess = (web.Event event) {
    opened.complete(request.result as web.IDBDatabase);
  }.toJS;
  request.onerror = (web.Event event) {
    opened.completeError('the engine could not open $name');
  }.toJS;
  final db = await opened.future.timeout(_bound);
  final tx = db.transaction('records'.toJS, 'readwrite');
  final done = Completer<void>();
  tx.oncomplete = (web.Event event) {
    done.complete();
  }.toJS;
  tx.objectStore('records').put(Uint8List(bytes).toJS, 'k'.toJS);
  await done.future.timeout(_bound);
  return db;
}

/// The length of the bytes at key `k` of the store `records` in the database
/// [name], read on a connection of its own.
Future<int> _engineReads(String name) async {
  final opened = Completer<web.IDBDatabase>();
  final request = _factory.open(name);
  request.onsuccess = (web.Event event) {
    opened.complete(request.result as web.IDBDatabase);
  }.toJS;
  final db = await opened.future.timeout(_bound);
  try {
    final get = db
        .transaction('records'.toJS, 'readonly')
        .objectStore('records')
        .get('k'.toJS);
    final done = Completer<int>();
    get.onsuccess = (web.Event event) {
      done.complete((get.result! as JSUint8Array).toDart.lengthInBytes);
    }.toJS;
    return await done.future.timeout(_bound);
  } finally {
    db.close();
  }
}

/// Every key of the store [store] of the bucket database [dbName].
Future<List<String>> _storeKeys(String dbName, String store) async {
  final opened = Completer<web.IDBDatabase>();
  final request = _factory.open(dbName);
  request.onsuccess = (web.Event event) {
    opened.complete(request.result as web.IDBDatabase);
  }.toJS;
  final db = await opened.future.timeout(_bound);
  try {
    final keys = db
        .transaction(store.toJS, 'readonly')
        .objectStore(store)
        .getAllKeys();
    final done = Completer<List<String>>();
    keys.onsuccess = (web.Event event) {
      done.complete([
        for (final key in (keys.result! as JSArray<JSAny?>).toDart)
          (key! as JSString).toDart,
      ]);
    }.toJS;
    return await done.future.timeout(_bound);
  } finally {
    db.close();
  }
}

/// Puts [name] among the tombstones of the bucket database [dbName] straight
/// through the browser, as a delete that a closing tab left would have.
Future<void> _plantTombstone(String dbName, String name) async {
  final opened = Completer<web.IDBDatabase>();
  final request = _factory.open(dbName);
  request.onsuccess = (web.Event event) {
    opened.complete(request.result as web.IDBDatabase);
  }.toJS;
  final db = await opened.future.timeout(_bound);
  try {
    final tx = db.transaction('volumes'.toJS, 'readwrite');
    final done = Completer<void>();
    tx.oncomplete = (web.Event event) {
      done.complete();
    }.toJS;
    tx
        .objectStore('volumes')
        .put({'databaseName': name}.jsify(), '.tombstone/$name'.toJS);
    await done.future.timeout(_bound);
  } finally {
    db.close();
  }
}

/// Waits, for at most five seconds, until [condition] holds.
Future<void> _eventually(Future<bool> Function() condition, String what) async {
  for (var i = 0; i < 100; i++) {
    if (await condition()) return;
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
  fail('$what did not happen within five seconds');
}

void runVolumesBattery() {
  group('Volumes on IndexedDB', () {
    late String dbName;
    late IndexedDbBackend backend;
    late VolumeHost volumes;
    final held = <web.IDBDatabase>[];

    IndexedDbBackend open(String name) {
      final made = IndexedDbBackend(dbName: name);
      addTearDown(made.dispose);
      return made;
    }

    setUp(() {
      dbName = 'cellar_volumes_${_databases++}';
      backend = open(dbName);
      volumes = backend.capabilities.volumes!;
    });

    tearDown(() async {
      for (final db in held) {
        db.close();
      }
      held.clear();
      for (final name in await _databaseNames()) {
        if (name.startsWith(dbName)) {
          final request = _factory.deleteDatabase(name);
          request.onsuccess = (web.Event event) {}.toJS;
        }
      }
    });

    Future<web.IDBDatabase> engineOpens(String name, {int bytes = 10}) async {
      final db = await _engineOpens(name, bytes: bytes);
      held.add(db);
      return db;
    }

    group('the operations', () {
      test('at answers the same database for the same key, and another for '
          'another key and for another bucket', () async {
        final first = await volumes.at('db/a');
        expect(await volumes.at('db/a'), first);
        expect(await volumes.at('db/b'), isNot(first));
        final other = open('${dbName}_other');
        expect(await other.capabilities.volumes!.at('db/a'), isNot(first));
        first as VolumeIndexedDb;
        expect(first.databaseName, startsWith('${dbName}__volume__'));
      });

      test(
        'two instances racing at(key) always answer the same name',
        () async {
          final other = open(dbName);
          for (var i = 0; i < 20; i++) {
            final key = 'race/k$i';
            final answers = await Future.wait([
              volumes.at(key),
              other.capabilities.volumes!.at(key),
            ]).timeout(_bound);
            expect(answers[0], answers[1], reason: 'round $i made two volumes');
          }
        },
      );

      test('list answers the keys by raw prefix, sorted', () async {
        for (final key in ['b/c', 'a2', 'a/b', 'a']) {
          await volumes.at(key);
        }
        expect(await volumes.keys(''), ['a', 'a/b', 'a2', 'b/c']);
        expect(await volumes.keys('a'), ['a', 'a/b', 'a2']);
        expect(await volumes.keys('a/'), ['a/b']);
        expect(await volumes.keys('zz'), isEmpty);
      });

      test('size is 0 for a key with none and for a database the engine has '
          'not created, and counts what the engine wrote', () async {
        expect(await volumes.size('none'), 0);
        final volume = await volumes.at('db/a') as VolumeIndexedDb;
        expect(await volumes.size('db/a'), 0);
        await engineOpens(volume.databaseName, bytes: 25);
        expect(await volumes.size('db/a'), 25);
      });

      test('a volume and an object may have the same key', () async {
        await backend.write('k', Uint8List(4));
        await volumes.at('k');
        expect(await backend.read('k'), Uint8List(4));
        await backend.delete('k');
        expect(await volumes.keys(''), ['k']);
        expect(await backend.list(''), isEmpty);
      });

      for (final (label, toOther) in [
        ('in a bucket', false),
        ('across buckets', true),
      ]) {
        group(label, () {
          late VolumeHost target;
          late VolumeIndexedDb source;

          setUp(() async {
            target = toOther
                ? open('${dbName}_other').capabilities.volumes!
                : volumes;
            source = await volumes.at('src') as VolumeIndexedDb;
            await engineOpens(source.databaseName, bytes: 12);
          });

          test('copy makes a new database with the same records', () async {
            await volumes.copyTo('src', target, 'dst');
            final copy = await target.at('dst') as VolumeIndexedDb;
            expect(copy.databaseName, isNot(source.databaseName));
            expect(await _engineReads(copy.databaseName), 12);
            expect(await volumes.at('src'), source);
          });

          test('move leaves no source, and the destination is whole', () async {
            await volumes.moveTo('src', target, 'dst');
            expect(await volumes.keys(''), toOther ? isEmpty : ['dst']);
            final moved = await target.at('dst') as VolumeIndexedDb;
            expect(await _engineReads(moved.databaseName), 12);
          });

          test('a destination that has a volume is a KeyConflictError and '
              'nothing changes', () async {
            final other = await target.at('dst');
            for (final act in [volumes.copyTo, volumes.moveTo]) {
              await expectLater(
                act('src', target, 'dst'),
                throwsA(
                  isA<KeyConflictError>().having((e) => e.key, 'key', 'dst'),
                ),
              );
            }
            expect(await target.at('dst'), other);
            expect(await volumes.at('src'), source);
          });

          test('a source with no volume is a FileNotFoundError', () async {
            for (final act in [volumes.copyTo, volumes.moveTo]) {
              await expectLater(
                act('absent', target, 'dst'),
                throwsA(
                  isA<FileNotFoundError>().having(
                    (e) => e.key,
                    'key',
                    'absent',
                  ),
                ),
              );
            }
          });
        });
      }

      test(
        'a move in one bucket copies nothing: the database name stays',
        () async {
          final volume = await volumes.at('db/a') as VolumeIndexedDb;
          await engineOpens(volume.databaseName);
          final before = await _databaseNames();

          await volumes.moveTo('db/a', volumes, 'db/b');

          expect(await volumes.keys(''), ['db/b']);
          expect(
            (await volumes.at('db/b') as VolumeIndexedDb).databaseName,
            volume.databaseName,
          );
          expect(await _databaseNames(), unorderedEquals(before));
          expect(
            (await _storeKeys(
              dbName,
              'volumes',
            )).where((key) => key.startsWith('.tombstone/')),
            isEmpty,
          );
        },
      );

      test('a copy to a host of another kind is an ArgumentError', () async {
        await volumes.at('k');
        await expectLater(
          volumes.copyTo('k', _OtherHost(), 'k'),
          throwsArgumentError,
        );
      });
    });

    group('a delete never waits', () {
      test('with a connection to the volume\'s database open, delete returns, '
          'at answers another database, and the tombstone is there', () async {
        final first = await volumes.at('db/a') as VolumeIndexedDb;
        final engine = await engineOpens(first.databaseName);

        await volumes.delete('db/a').timeout(_bound);

        final second = await volumes.at('db/a') as VolumeIndexedDb;
        expect(second.databaseName, isNot(first.databaseName));
        expect(
          await _storeKeys(dbName, 'volumes'),
          contains('.tombstone/${first.databaseName}'),
        );
        expect(await _databaseNames(), contains(first.databaseName));

        engine.close();
        held.remove(engine);
        await _eventually(
          () async => !(await _databaseNames()).contains(first.databaseName),
          'the removal of the database once the connection closed',
        );
        await _eventually(
          () async => !(await _storeKeys(
            dbName,
            'volumes',
          )).any((key) => key.startsWith('.tombstone/')),
          'the removal of the tombstone',
        );
      });

      test('the sweep of a reopen removes the database a tombstone names, '
          'and returns while a connection still holds it', () async {
        final volume = await volumes.at('db/a') as VolumeIndexedDb;
        final engine = await engineOpens(volume.databaseName);
        await backend.dispose();
        await _plantTombstone(dbName, volume.databaseName);

        final reopened = open(dbName);
        await reopened.sweepTombstones().timeout(_bound);
        expect(await _databaseNames(), contains(volume.databaseName));
        expect(
          await _storeKeys(dbName, 'volumes'),
          contains('.tombstone/${volume.databaseName}'),
        );

        engine.close();
        held.remove(engine);
        await _eventually(
          () async => !(await _databaseNames()).contains(volume.databaseName),
          'the removal of the database',
        );
        await _eventually(
          () async => !(await _storeKeys(
            dbName,
            'volumes',
          )).any((key) => key.startsWith('.tombstone/')),
          'the removal of the tombstone',
        );
      });

      test('delete of a key with none is no error', () async {
        await volumes.delete('nothing/here').timeout(_bound);
        expect(await _storeKeys(dbName, 'volumes'), isEmpty);
      });
    });

    group('a copy that does not commit', () {
      test('leaves a tombstone and no record, and the sweep removes the half '
          'copy', () async {
        final source = await volumes.at('db/a') as VolumeIndexedDb;
        await engineOpens(source.databaseName);
        final other = open('${dbName}_other');
        final otherName = '${dbName}_other';

        // The commit of the copy is the only put of a record under this key.
        final failing = _FailCommit('db/copy');
        addTearDown(failing.restore);
        await expectLater(
          volumes.copyTo('db/a', other.capabilities.volumes!, 'db/copy'),
          throwsA(isA<StorageError>()),
        );
        failing.restore();

        expect(await other.capabilities.volumes!.keys(''), isEmpty);
        final tombstones = (await _storeKeys(
          otherName,
          'volumes',
        )).where((key) => key.startsWith('.tombstone/'));
        expect(tombstones, hasLength(1));
        final half = tombstones.single.substring('.tombstone/'.length);
        expect(await _databaseNames(), contains(half));

        await other.sweepTombstones().timeout(_bound);
        await _eventually(
          () async => !(await _databaseNames()).contains(half),
          'the removal of the half copy',
        );
        await _eventually(
          () async => (await _storeKeys(otherName, 'volumes')).isEmpty,
          'the removal of the tombstone',
        );
        expect(await _databaseNames(), contains(source.databaseName));
      });
    });

    group('tombstones are never listed', () {
      test(
        'keys leaves them out, and a volume key cannot collide with one',
        () async {
          final volume = await volumes.at('tombstone/x') as VolumeIndexedDb;
          await engineOpens(volume.databaseName);
          await volumes.delete('tombstone/x');
          await volumes.at('tombstone/y');
          expect(
            (await _storeKeys(
              dbName,
              'volumes',
            )).where((key) => key.startsWith('.tombstone/')),
            isNotEmpty,
          );

          expect(await volumes.keys(''), ['tombstone/y']);
          expect(await volumes.keys('tombstone/'), ['tombstone/y']);
          await expectLater(
            volumes.at('.tombstone/x'),
            throwsA(isA<InvalidKeyError>()),
          );
          await expectLater(
            volumes.keys('.tombstone/'),
            throwsA(isA<InvalidKeyError>()),
          );
        },
      );

      test('no object listing sees a volume or a tombstone, and a change of '
          'the registry is no commit', () async {
        await backend.write('o', Uint8List(3));
        final marks = backend.capabilities.otherWriters!;
        final other = open(dbName);
        final before = await other.capabilities.otherWriters!.mark();
        final volume = await volumes.at('o') as VolumeIndexedDb;
        await volumes.at('o2');
        await volumes.moveTo('o2', volumes, 'o3');
        await volumes.delete('o3');
        await volumes.delete('o');
        expect(volume.key, 'o');

        expect([for (final info in await backend.list('')) info.key], ['o']);
        final page = await backend.listPage('', limit: 10);
        expect([for (final e in page.entries) e.key], ['o']);
        expect(await other.capabilities.otherWriters!.mark(), before);
        expect(marks, isNotNull);
      });
    });
  });
}

/// A host of another substrate than IndexedDB.
final class _OtherHost implements VolumeHost {
  @override
  Future<Volume> at(String key) async =>
      const VolumeDirectory(key: 'k', path: '/p');

  @override
  Future<List<String>> keys(String prefix) async => const [];

  @override
  Future<int> size(String key) async => 0;

  @override
  Future<void> delete(String key) async {}

  @override
  Future<void> copyTo(String key, VolumeHost dest, String destKey) async {}

  @override
  Future<void> moveTo(String key, VolumeHost dest, String destKey) async {}
}

/// Makes the transaction that commits the copy to [key] abort, by patching
/// `IDBObjectStore.put` of the page to throw for that key in the registry
/// alone, until [restore].
final class _FailCommit {
  _FailCommit(this.key) {
    final proto = globalContext
        .getProperty<JSObject>('IDBObjectStore'.toJS)
        .getProperty<JSObject>('prototype'.toJS);
    _original = proto.getProperty<JSFunction>('put'.toJS);
    final factory = globalContext
        .getProperty<JSFunction>('Function'.toJS)
        .callAsConstructor<JSFunction>(
          'original'.toJS,
          'return function (value, key) {'
                  ' if (key === "$key" && this.name === "volumes") {'
                  ' throw new DOMException("simulated", "DataError"); }'
                  ' return original.apply(this, arguments); };'
              .toJS,
        );
    proto.setProperty(
      'put'.toJS,
      factory.callAsFunction(null, _original) as JSFunction,
    );
    _proto = proto;
  }

  final String key;
  late final JSObject _proto;
  late final JSFunction _original;

  /// Puts the browser's own `put` back; harmless when called again.
  void restore() => _proto.setProperty('put'.toJS, _original);
}
