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
import 'package:cellar/src/backends/indexed_db/indexed_db_backend_web.dart'
    show volumeCopyBeforeCommit;
import 'package:test/test.dart';
import 'package:web/web.dart' as web;

const _bound = Duration(seconds: 10);

var _databases = 0;

web.IDBFactory get _factory => web.window.self.indexedDB;

Future<List<String>> _databaseNames() async {
  final infos = await _factory.databases().toDart;
  return [for (final info in infos.toDart) info.name];
}

/// The records the engine still reads through its open connection [db]. A
/// database whose delete waits for that connection is the engine's until it
/// closes: this is what the wait is for. Whether the browser still lists such
/// a database is its own business (Firefox 126 does not, later ones do).
Future<int> _engineCounts(web.IDBDatabase db) async {
  final done = Completer<int>();
  final request = db.transaction('records'.toJS).objectStore('records').count();
  request.onsuccess = (web.Event event) {
    done.complete((request.result as JSNumber).toDartInt);
  }.toJS;
  request.onerror = (web.Event event) {
    done.completeError('the engine could not read its database');
  }.toJS;
  return done.future.timeout(_bound);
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

/// Every key of the store [store] of the bucket database [databaseName].
Future<List<String>> _storeKeys(String databaseName, String store) async {
  final opened = Completer<web.IDBDatabase>();
  final request = _factory.open(databaseName);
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

/// Puts [name] among the tombstones of the bucket database [databaseName] straight
/// through the browser, as a delete (or, with [kind] `copy`, a copy) that a
/// closing tab left would have, put at [putAt] (now by default).
Future<void> _plantTombstone(
  String databaseName,
  String name, {
  String kind = 'delete',
  DateTime? putAt,
}) async {
  final opened = Completer<web.IDBDatabase>();
  final request = _factory.open(databaseName);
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
        .put(
          {
            'databaseName': name,
            'kind': kind,
            'putAt': (putAt ?? DateTime.now()).toUtc().millisecondsSinceEpoch,
          }.jsify(),
          '.tombstone/$name'.toJS,
        );
    await done.future.timeout(_bound);
  } finally {
    db.close();
  }
}

/// Deletes the record [key] of the object store [store] of the bucket
/// database [databaseName] straight through the browser.
Future<void> _deleteRecord(
  String databaseName,
  String store,
  String key,
) async {
  final opened = Completer<web.IDBDatabase>();
  final request = _factory.open(databaseName);
  request.onsuccess = (web.Event event) {
    opened.complete(request.result as web.IDBDatabase);
  }.toJS;
  final db = await opened.future.timeout(_bound);
  try {
    final tx = db.transaction(store.toJS, 'readwrite');
    final done = Completer<void>();
    tx.oncomplete = (web.Event event) {
      done.complete();
    }.toJS;
    tx.objectStore(store).delete(key.toJS);
    await done.future.timeout(_bound);
  } finally {
    db.close();
  }
}

/// The version and the object store names of the database [name].
Future<(int, List<String>)> _shapeOf(String name) async {
  final opened = Completer<web.IDBDatabase>();
  final request = _factory.open(name);
  request.onsuccess = (web.Event event) {
    opened.complete(request.result as web.IDBDatabase);
  }.toJS;
  final db = await opened.future.timeout(_bound);
  try {
    return (
      db.version,
      [
        for (var i = 0; i < db.objectStoreNames.length; i++)
          db.objectStoreNames.item(i)!,
      ]..sort(),
    );
  } finally {
    db.close();
  }
}

/// Makes the database [name] at [version] with the object stores [stores],
/// and puts one record in each, as an older build would have left it.
Future<void> _makeOldDatabase(
  String name,
  int version,
  List<String> stores,
) async {
  final opened = Completer<web.IDBDatabase>();
  final request = _factory.open(name, version);
  request.onupgradeneeded = (web.IDBVersionChangeEvent event) {
    final db = request.result as web.IDBDatabase;
    for (final store in stores) {
      db.createObjectStore(store);
    }
  }.toJS;
  request.onsuccess = (web.Event event) {
    opened.complete(request.result as web.IDBDatabase);
  }.toJS;
  final db = await opened.future.timeout(_bound);
  try {
    final tx = db.transaction(
      [for (final store in stores) store.toJS].toJS,
      'readwrite',
    );
    final done = Completer<void>();
    tx.oncomplete = (web.Event event) {
      done.complete();
    }.toJS;
    for (final store in stores) {
      tx.objectStore(store).put('old'.toJS, 'k'.toJS);
    }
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
    late String databaseName;
    late IndexedDbBackend backend;
    late VolumeHost volumes;
    final held = <web.IDBDatabase>[];

    IndexedDbBackend open(String name) {
      final made = IndexedDbBackend(databaseName: name);
      addTearDown(made.dispose);
      return made;
    }

    setUp(() {
      databaseName = 'cellar_volumes_${_databases++}';
      backend = open(databaseName);
      volumes = backend.capabilities.volumes!;
    });

    tearDown(() async {
      for (final db in held) {
        db.close();
      }
      held.clear();
      for (final name in await _databaseNames()) {
        if (name.startsWith(databaseName)) {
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
        final first = await volumes.create('db/a');
        expect(await volumes.create('db/a'), first);
        expect(await volumes.create('db/b'), isNot(first));
        final other = open('${databaseName}_other');
        expect(await other.capabilities.volumes!.create('db/a'), isNot(first));
        first as VolumeIndexedDb;
        expect(first.databaseName, startsWith('${databaseName}__volume__'));
      });

      test(
        'two instances racing at(key) always answer the same name',
        () async {
          final other = open(databaseName);
          for (var i = 0; i < 20; i++) {
            final key = 'race/k$i';
            final answers = await Future.wait([
              volumes.create(key),
              other.capabilities.volumes!.create(key),
            ]).timeout(_bound);
            expect(answers[0], answers[1], reason: 'round $i made two volumes');
          }
        },
      );

      test('list answers the keys by raw prefix, sorted', () async {
        for (final key in ['b/c', 'a2', 'a/b', 'a']) {
          await volumes.create(key);
        }
        expect(await volumes.keys(''), ['a', 'a/b', 'a2', 'b/c']);
        expect(await volumes.keys('a'), ['a', 'a/b', 'a2']);
        expect(await volumes.keys('a/'), ['a/b']);
        expect(await volumes.keys('zz'), isEmpty);
      });

      test('size is 0 for a key with none and for a database the engine has '
          'not created, and counts what the engine wrote', () async {
        expect(await volumes.size('none'), 0);
        final volume = await volumes.create('db/a') as VolumeIndexedDb;
        expect(await volumes.size('db/a'), 0);
        await engineOpens(volume.databaseName, bytes: 25);
        expect(await volumes.size('db/a'), 25);
      });

      test('a volume and an object may have the same key', () async {
        await backend.write('k', Uint8List(4));
        await volumes.create('k');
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
                ? open('${databaseName}_other').capabilities.volumes!
                : volumes;
            source = await volumes.create('src') as VolumeIndexedDb;
            await engineOpens(source.databaseName, bytes: 12);
          });

          test('copy makes a new database with the same records', () async {
            await volumes.copyTo('src', target, 'dst');
            final copy = await target.create('dst') as VolumeIndexedDb;
            expect(copy.databaseName, isNot(source.databaseName));
            expect(await _engineReads(copy.databaseName), 12);
            expect(await volumes.create('src'), source);
          });

          test('move leaves no source, and the destination is whole', () async {
            await volumes.moveTo('src', target, 'dst');
            expect(await volumes.keys(''), toOther ? isEmpty : ['dst']);
            final moved = await target.create('dst') as VolumeIndexedDb;
            expect(await _engineReads(moved.databaseName), 12);
          });

          test('a destination that has a volume is a KeyConflictError and '
              'nothing changes', () async {
            final other = await target.create('dst');
            for (final act in [volumes.copyTo, volumes.moveTo]) {
              await expectLater(
                act('src', target, 'dst'),
                throwsA(
                  isA<KeyConflictError>().having((e) => e.key, 'key', 'dst'),
                ),
              );
            }
            expect(await target.create('dst'), other);
            expect(await volumes.create('src'), source);
          });

          test('a source with no volume is a ObjectNotFoundError', () async {
            for (final act in [volumes.copyTo, volumes.moveTo]) {
              await expectLater(
                act('absent', target, 'dst'),
                throwsA(
                  isA<ObjectNotFoundError>().having(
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
          final volume = await volumes.create('db/a') as VolumeIndexedDb;
          await engineOpens(volume.databaseName);
          final before = await _databaseNames();

          await volumes.moveTo('db/a', volumes, 'db/b');

          expect(await volumes.keys(''), ['db/b']);
          expect(
            (await volumes.create('db/b') as VolumeIndexedDb).databaseName,
            volume.databaseName,
          );
          expect(await _databaseNames(), unorderedEquals(before));
          expect(
            (await _storeKeys(
              databaseName,
              'volumes',
            )).where((key) => key.startsWith('.tombstone/')),
            isEmpty,
          );
        },
      );

      test('a copy to a host of another kind is an ArgumentError', () async {
        await volumes.create('k');
        await expectLater(
          volumes.copyTo('k', _OtherHost(), 'k'),
          throwsArgumentError,
        );
      });
    });

    group('a delete never waits', () {
      test('with a connection to the volume\'s database open, delete returns, '
          'at answers another database, and the tombstone is there', () async {
        final first = await volumes.create('db/a') as VolumeIndexedDb;
        final engine = await engineOpens(first.databaseName);

        await volumes.delete('db/a').timeout(_bound);

        final second = await volumes.create('db/a') as VolumeIndexedDb;
        expect(second.databaseName, isNot(first.databaseName));
        expect(
          await _storeKeys(databaseName, 'volumes'),
          contains('.tombstone/${first.databaseName}'),
        );
        expect(await _engineCounts(engine), 1);

        engine.close();
        held.remove(engine);
        await _eventually(
          () async => !(await _databaseNames()).contains(first.databaseName),
          'the removal of the database once the connection closed',
        );
        await _eventually(
          () async => !(await _storeKeys(
            databaseName,
            'volumes',
          )).any((key) => key.startsWith('.tombstone/')),
          'the removal of the tombstone',
        );
      });

      test('the sweep of a reopen removes the database a tombstone names, '
          'and returns while a connection still holds it', () async {
        final volume = await volumes.create('db/a') as VolumeIndexedDb;
        final engine = await engineOpens(volume.databaseName);
        await backend.dispose();
        await _plantTombstone(databaseName, volume.databaseName);

        final reopened = open(databaseName);
        await reopened.sweepTombstones().timeout(_bound);
        expect(await _engineCounts(engine), 1);
        expect(
          await _storeKeys(databaseName, 'volumes'),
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
            databaseName,
            'volumes',
          )).any((key) => key.startsWith('.tombstone/')),
          'the removal of the tombstone',
        );
      });

      test('delete of a key with none is no error', () async {
        await volumes.delete('nothing/here').timeout(_bound);
        expect(await _storeKeys(databaseName, 'volumes'), isEmpty);
      });
    });

    group('a copy in flight', () {
      test('survives another instance opening: its sweep leaves the new '
          'database, and the copy commits with every byte', () async {
        final source = await volumes.create('db/a') as VolumeIndexedDb;
        await engineOpens(source.databaseName, bytes: 12);
        final otherName = '${databaseName}_other';
        final other = open(otherName);
        final reached = Completer<void>();
        final release = Completer<void>();
        volumeCopyBeforeCommit = (destKey) async {
          volumeCopyBeforeCommit = null;
          reached.complete();
          await release.future;
        };
        addTearDown(() => volumeCopyBeforeCommit = null);

        final copy = volumes.copyTo(
          'db/a',
          other.capabilities.volumes!,
          'db/copy',
        );
        await reached.future.timeout(_bound);
        final tombstones = (await _storeKeys(
          otherName,
          'volumes',
        )).where((key) => key.startsWith('.tombstone/'));
        expect(tombstones, hasLength(1));
        final half = tombstones.single.substring('.tombstone/'.length);

        await open(otherName).sweepTombstones().timeout(_bound);
        expect(await _databaseNames(), contains(half));
        expect(
          await _storeKeys(otherName, 'volumes'),
          contains('.tombstone/$half'),
        );

        release.complete();
        await copy.timeout(_bound);
        final made = await other.capabilities.volumes!.create(
          'db/copy',
        ) as VolumeIndexedDb;
        expect(made.databaseName, half);
        expect(await _engineReads(made.databaseName), 12);
        expect(await _databaseNames(), contains(half));
      });

      test('whose tombstone was removed fails with a WriteError for the '
          'destination key and leaves no record', () async {
        final source = await volumes.create('db/a') as VolumeIndexedDb;
        await engineOpens(source.databaseName);
        final otherName = '${databaseName}_other';
        final other = open(otherName);
        volumeCopyBeforeCommit = (destKey) async {
          volumeCopyBeforeCommit = null;
          for (final key in await _storeKeys(otherName, 'volumes')) {
            if (key.startsWith('.tombstone/')) {
              await _deleteRecord(otherName, 'volumes', key);
            }
          }
        };
        addTearDown(() => volumeCopyBeforeCommit = null);

        await expectLater(
          volumes.copyTo('db/a', other.capabilities.volumes!, 'db/copy'),
          throwsA(isA<WriteError>().having((e) => e.key, 'key', 'db/copy')),
        );

        expect(await other.capabilities.volumes!.keys(''), isEmpty);
        expect(await _storeKeys(otherName, 'volumes'), isEmpty);
      });
    });

    group('the sweep of tombstones', () {
      test('removes a delete\'s at once and a copy\'s only when it is a day '
          'old', () async {
        Future<String> leftover(String key) async {
          final volume = await volumes.create(key) as VolumeIndexedDb;
          final engine = await engineOpens(volume.databaseName);
          engine.close();
          held.remove(engine);
          return volume.databaseName;
        }

        final oldCopy = await leftover('x/oldcopy');
        final youngCopy = await leftover('x/youngcopy');
        final freshDelete = await leftover('x/delete');
        await backend.dispose();
        await _deleteRecord(databaseName, 'volumes', 'x/oldcopy');
        await _deleteRecord(databaseName, 'volumes', 'x/youngcopy');
        await _deleteRecord(databaseName, 'volumes', 'x/delete');
        final now = DateTime.now();
        await _plantTombstone(
          databaseName,
          oldCopy,
          kind: 'copy',
          putAt: now.subtract(const Duration(days: 2)),
        );
        await _plantTombstone(
          databaseName,
          youngCopy,
          kind: 'copy',
          putAt: now.subtract(const Duration(hours: 1)),
        );
        await _plantTombstone(databaseName, freshDelete);

        await open(databaseName).sweepTombstones().timeout(_bound);

        await _eventually(
          () async {
            final names = await _databaseNames();
            return !names.contains(oldCopy) &&
                !names.contains(freshDelete) &&
                names.contains(youngCopy);
          },
          'the removal of the old copy and of the delete, and not of the young copy',
        );
        expect(
          (await _storeKeys(
            databaseName,
            'volumes',
          )).where((key) => key.startsWith('.tombstone/')),
          ['.tombstone/$youngCopy'],
        );
      });
    });

    group('the schema', () {
      test('a database a development build made at version 2 loses its '
          'registry store, and takes volumes', () async {
        await _makeOldDatabase(databaseName, 2, ['files', 'engines']);
        final fresh = open(databaseName);

        final volume = await fresh.capabilities.volumes!.create('db/a');

        expect(volume, isA<VolumeIndexedDb>());
        final (version, stores) = await _shapeOf(databaseName);
        expect(version, 3);
        expect(stores, ['files', 'volumes']);
        expect(await fresh.capabilities.volumes!.keys(''), ['db/a']);
      });

      test('a database made by 1.0.0, at version 1, opens and takes '
          'volumes', () async {
        await _makeOldDatabase(databaseName, 1, ['files']);
        final fresh = open(databaseName);

        await fresh.capabilities.volumes!.create('db/a');

        final (version, stores) = await _shapeOf(databaseName);
        expect(version, 3);
        expect(stores, ['files', 'volumes']);
      });
    });

    group('a copy that does not commit', () {
      test('leaves a tombstone and no record, and the sweep removes the half '
          'copy', () async {
        final source = await volumes.create('db/a') as VolumeIndexedDb;
        await engineOpens(source.databaseName);
        final other = open('${databaseName}_other');
        final otherName = '${databaseName}_other';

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

        // A copy's tombstone is left alone for a day, since a tab may still be
        // filling the database.
        await other.sweepTombstones().timeout(_bound);
        expect(await _databaseNames(), contains(half));
        await _plantTombstone(
          otherName,
          half,
          kind: 'copy',
          putAt: DateTime.now().subtract(const Duration(days: 2)),
        );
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
          final volume = await volumes.create('tombstone/x') as VolumeIndexedDb;
          await engineOpens(volume.databaseName);
          await volumes.delete('tombstone/x');
          await volumes.create('tombstone/y');
          expect(
            (await _storeKeys(
              databaseName,
              'volumes',
            )).where((key) => key.startsWith('.tombstone/')),
            isNotEmpty,
          );

          expect(await volumes.keys(''), ['tombstone/y']);
          expect(await volumes.keys('tombstone/'), ['tombstone/y']);
          await expectLater(
            volumes.create('.tombstone/x'),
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
        final other = open(databaseName);
        final before = await other.capabilities.otherWriters!.mark();
        final volume = await volumes.create('o') as VolumeIndexedDb;
        await volumes.create('o2');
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
  Future<Volume> create(String key) async =>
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
