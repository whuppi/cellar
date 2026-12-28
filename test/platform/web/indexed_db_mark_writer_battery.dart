/// The IndexedDB mark's `writer` gate: a mark that names a minor above
/// this build's makes the build read the store and change nothing in it. The
/// marks are raised by plain IndexedDB calls, never through cellar.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/src/backends/indexed_db/format/indexed_db_schema.dart';
import 'package:cellar/src/foundation/event_loop/event_loop.dart';
import 'package:test/test.dart';
import 'package:web/web.dart' as web;

import 'package:cellar/cellar.dart';
import 'package:cellar/src/backends/indexed_db/format/old_objects_engine.dart'
    show debugBeforeDrain;
import 'package:cellar/src/backends/indexed_db/store/idb_connection.dart'
    show debugBeforeRepairOpen;
import 'package:cellar/src/backends/indexed_db/indexed_db_backend_web.dart'
    show
        indexedDbBackendHoldsOlderObjects,
        indexedDbBackendOpening,
        indexedDbBackendSettled;

import '../../../tool/compat/web/idb_io.dart';
import '../../harness/gate_refusal_matcher.dart';
import '../../harness/test_scoped_store.dart';
import 'indexed_db_fixture_loader.dart';
import 'indexed_db_helpers.dart';
import 'old_stores.dart';

var _databases = 0;

/// Raises the database [name] to [version] and puts [mark] at `reserved/format`
/// in that upgrade, the way a newer build does; the open connections of the
/// page get `versionchange` first. A null [mark] deletes the row.
Future<void> _raiseMark(String name, int version, Object? mark) async {
  final opened = Completer<void>();
  final request = web.window.indexedDB.open(name, version);
  request.onupgradeneeded = (web.IDBVersionChangeEvent event) {
    final reserved = request.transaction!.objectStore('reserved');
    if (mark == null) {
      reserved.delete('format'.toJS);
    } else {
      reserved.put((mark as Map<String, Object?>).jsify(), 'format'.toJS);
    }
  }.toJS;
  request.onsuccess = (web.Event event) {
    (request.result as web.IDBDatabase).close();
    opened.complete();
  }.toJS;
  request.onerror = (web.Event event) {
    opened.completeError(StateError('the upgrade to $version failed'));
  }.toJS;
  await opened.future;
}

/// The version of the database [name], from an open that names none, as the
/// open of another tab sends it.
Future<int> _versionOf(String name) async {
  final opened = Completer<int>();
  final request = web.window.indexedDB.open(name);
  request.onsuccess = (web.Event event) {
    final db = request.result as web.IDBDatabase;
    opened.complete(db.version);
    db.close();
  }.toJS;
  request.onerror = (web.Event event) {
    opened.completeError(StateError('the open of $name failed'));
  }.toJS;
  return opened.future;
}

/// Creates the database [name] at [version] with [stores] and [mark] at
/// `reserved/format`: a database a build of an older minor left, missing the
/// stores that [stores] does not name.
Future<void> _makeStores(
  String name,
  int version,
  List<String> stores,
  Map<String, Object?> mark,
) async {
  final opened = Completer<void>();
  final request = web.window.indexedDB.open(name, version);
  request.onupgradeneeded = (web.IDBVersionChangeEvent event) {
    final db = request.result as web.IDBDatabase;
    for (final store in stores) {
      db.createObjectStore(store);
    }
    request.transaction!
        .objectStore('reserved')
        .put(mark.jsify(), 'format'.toJS);
  }.toJS;
  request.onsuccess = (web.Event event) {
    (request.result as web.IDBDatabase).close();
    opened.complete();
  }.toJS;
  request.onerror = (web.Event event) {
    opened.completeError(StateError('the make of $name failed'));
  }.toJS;
  await opened.future;
}

Future<Map<String, Object?>> _markOf(String name) async =>
    ((await rawGet(name, 'reserved', 'format'.toJS))!.dartify()! as Map)
        .cast<String, Object?>();

Future<Uint8List> _dumpOf(String name) async =>
    dumpDatabases(await databasesOf(name));

Uint8List _bytes(int seed) => Uint8List.fromList([seed, seed, seed]);

/// Every mutation the backend's own surface offers, and the volume and age
/// stamp ones. Each runs on a database whose mark names a minor above this
/// build's, and must throw `IncompatibleStoreError` with `readable` true and
/// leave every store of the name unchanged.
final Map<String, Future<void> Function(IndexedDbBackend b, String n)>
_mutations = {
  'write': (b, n) => b.write('w', _bytes(1)),
  'writeStream': (b, n) => b.writeStream('s', Stream.value(_bytes(2))),
  'delete': (b, n) => b.delete('k'),
  'deletePrefix': (b, n) => b.deletePrefix('k'),
  'copy': (b, n) => b.copy('k', 'k_copy'),
  'move': (b, n) => b.capabilities.mover!.move('k', 'k_moved'),
  'replaceMetadata': (b, n) => b.replaceMetadata('k', metadata: {'a': 'b'}),
  'age stamp': (b, n) async {
    final head = (await b.head('k'))!;
    await b.capabilities.ageStamps!.stamp(
      'k',
      agedFrom: DateTime.utc(2020),
      ifMatch: head.etag!,
    );
  },
  'clear': (b, n) => b.capabilities.clearer!.clear(),
  'volume create': (b, n) async {
    await b.capabilities.volumes!.create('v1');
  },
  'volume delete': (b, n) => b.capabilities.volumes!.delete('v0'),
  'volume copy': (b, n) =>
      b.capabilities.volumes!.copyTo('v0', b.capabilities.volumes!, 'v0_copy'),
  'volume move': (b, n) =>
      b.capabilities.volumes!.moveTo('v0', b.capabilities.volumes!, 'v0_moved'),
};

/// Seeds a database: an object `k` with a stamp, and a volume `v0`.
Future<String> _seededAndRaised(String name) async {
  final seed = IndexedDbBackend(databaseName: name);
  await seed.write('k', _bytes(3));
  await seed.capabilities.volumes!.create('v0');
  await seed.dispose();
  await rawPutPart(name, 'leftover', '0123456789abcdef', 0, _bytes(4));
  final raised = (await _markOf(name))..['writer'] = 1;
  final next = nextRepairOf(databaseVersionOf(indexedDbSchemaVersion));
  await _raiseMark(name, next, raised);
  return name;
}

/// Registers the `writer` tests of the IndexedDB mark.
void registerIndexedDbMarkWriterTests() {
  group('the IndexedDB mark, writer: the gate covers every change', () {
    setUpAll(loadOldStores);
    for (final entry in _mutations.entries) {
      test('${entry.key} throws readable and changes no store', () async {
        final name = await _seededAndRaised('cellar_mark_gate_${_databases++}');
        final before = await _dumpOf(name);
        final backend = IndexedDbBackend(databaseName: name);
        addTearDown(backend.dispose);
        await expectLater(
          entry.value(backend, name),
          throwsA(
            isA<IncompatibleStoreError>().having(
              (error) => error.readable,
              'readable',
              isTrue,
            ),
          ),
        );
        expect(await _dumpOf(name), orderedEquals(before));
      });
    }

    test('a writer refusal names the minor its mark asks for and this build\'s '
        'minor', () async {
      final name = await _seededAndRaised('cellar_mark_names_${_databases++}');
      final backend = IndexedDbBackend(databaseName: name);
      addTearDown(backend.dispose);
      await expectLater(
        backend.write('w', _bytes(1)),
        throwsA(
          gateRefusal(owner: 'indexed_db', readable: true, requiredMinor: 1),
        ),
      );
    });

    test('a mark whose reader is above this build refuses every call, '
        'unreadable, and reports superseded', () async {
      final name = 'cellar_mark_reader_${_databases++}';
      final seed = IndexedDbBackend(databaseName: name);
      await seed.write('k', Uint8List.fromList([1, 2, 3]));
      await seed.dispose();

      final raised = (await _markOf(name))..['reader'] = 1;
      await rawPut(name, 'reserved', 'format'.toJS, raised.jsify()!);

      final backend = IndexedDbBackend(databaseName: name);
      addTearDown(backend.dispose);
      await expectLater(
        backend.read('k'),
        throwsA(
          gateRefusal(owner: 'indexed_db', readable: false, requiredMinor: 1),
        ),
      );
      await expectLater(
        backend.write('k2', Uint8List.fromList([9])),
        throwsA(isA<IncompatibleStoreError>()),
      );
      expect(
        backend.capabilities.storeAccess!.access,
        StoreAccess.supersededByNewerBuild,
      );
    });

    test('a mark raised to writer between a repair\'s look and its upgrade '
        'aborts the upgrade: nothing is repaired, and the tab reads only', () async {
      final name = 'cellar_mark_race_${_databases++}';
      await _makeStores(
        name,
        databaseVersionOf(indexedDbSchemaVersion),
        ['objects', 'reserved'],
        {'v': 2, 'born': 2, 'minor': 0},
      );
      late Uint8List before;
      debugBeforeRepairOpen = () async {
        await rawPut(
          name,
          'reserved',
          'format'.toJS,
          {'v': 2, 'born': 2, 'minor': 0, 'writer': 1}.jsify()!,
        );
        before = await _dumpOf(name);
      };
      addTearDown(() => debugBeforeRepairOpen = null);

      final backend = IndexedDbBackend(databaseName: name);
      addTearDown(backend.dispose);
      expect(await backend.exists('k'), isFalse);
      expect(
        backend.capabilities.storeAccess!.access,
        StoreAccess.readOnlyByNewerBuild,
      );
      await expectLater(
        backend.write('k', Uint8List.fromList([9])),
        throwsA(
          isA<IncompatibleStoreError>().having(
            (error) => error.readable,
            'readable',
            isTrue,
          ),
        ),
      );
      // Chrome 92 can show a connection that opens soon after an aborted
      // upgrade the version and the stores of that upgrade, until it has let
      // the database go. Nothing of it was stored, so with every connection
      // closed the look is repeated. A repair that was stored never goes away.
      await backend.dispose();
      var after = await _dumpOf(name);
      for (var look = 1; look < 300; look++) {
        if (utf8.decode(after) == utf8.decode(before)) break;
        await eventLoopTurn();
        after = await _dumpOf(name);
      }
      expect(utf8.decode(after), utf8.decode(before));
    });

    test('a mark raised in an upgrade while a repair and another open wait: '
        'both opens are answered, and the repair changes nothing', () async {
      final name = 'cellar_mark_waiting_${_databases++}';
      final version = databaseVersionOf(indexedDbSchemaVersion);
      await _makeStores(
        name,
        version,
        ['objects', 'reserved'],
        {'v': 2, 'born': 2, 'minor': 0},
      );
      late Uint8List before;
      late Future<int> other;
      debugBeforeRepairOpen = () async {
        debugBeforeRepairOpen = null;
        await _raiseMark(name, nextRepairOf(version), {
          'v': 2,
          'born': 2,
          'minor': 0,
          'writer': 1,
        });
        before = await _dumpOf(name);
        // Sent in the turn after the repair's own open, so it waits behind it.
        other = eventLoopTurn().then((_) => _versionOf(name));
      };
      addTearDown(() => debugBeforeRepairOpen = null);

      final backend = IndexedDbBackend(databaseName: name);
      addTearDown(backend.dispose);
      expect(await backend.exists('k'), isFalse);
      expect(await other, nextRepairOf(version));
      expect(
        backend.capabilities.storeAccess!.access,
        StoreAccess.readOnlyByNewerBuild,
      );
      await expectLater(
        backend.write('k', Uint8List.fromList([9])),
        throwsA(
          isA<IncompatibleStoreError>().having(
            (error) => error.readable,
            'readable',
            isTrue,
          ),
        ),
      );
      expect(await _dumpOf(name), orderedEquals(before));
    });

    test('the background sweep throws nothing and changes no store', () async {
      final name = await _seededAndRaised('cellar_mark_sweep_${_databases++}');
      final before = await _dumpOf(name);
      final backend = IndexedDbBackend(databaseName: name);
      addTearDown(backend.dispose);
      await backend.capabilities.leftovers!.sweep();
      await backend.capabilities.leftovers!.sweep(
        deletionNow: DateTime.utc(2100),
      );
      expect(await _dumpOf(name), orderedEquals(before));
    });

    test('a 1.0.0 store opened by a 2.x build, then raised to writer above: '
        'its old objects read, and the drain and the rungs skip in silence', () async {
      final name = 'cellar_mark_drain_${_databases++}';
      await loadStoreFixture(name, defaultStackStore);

      // A 2.x build opens the 1.0.0 store: the 2.0.0 stores and the mark are
      // made, and the drain is held before its first move, so every old
      // record is still in `files`. The instance is not disposed while the
      // drain is held (dispose waits for it); the raised mark's upgrade closes
      // its connection on `versionchange`, the browser's own close.
      final drainHeld = Completer<void>();
      debugBeforeDrain = () => drainHeld.future;
      final first = IndexedDbBackend(databaseName: name);
      await indexedDbBackendOpening(first);
      debugBeforeDrain = null;

      // The opening wrote no mark (a mark is written by the first write), so
      // the mark is raised whole: this build's version, born at 1 as a 1.0.0
      // store is, and writer above this build.
      final next = nextRepairOf(databaseVersionOf(indexedDbSchemaVersion));
      await _raiseMark(name, next, {
        'v': 2,
        'born': 1,
        'minor': 0,
        'writer': 1,
      });
      final before = await _dumpOf(name);

      final notices = <String>[];
      final backend = IndexedDbBackend(
        databaseName: name,
        onNotice: (notice) => notices.add(notice.message),
      );
      addTearDown(backend.dispose);
      await indexedDbBackendOpening(backend);
      expect(indexedDbBackendHoldsOlderObjects(backend), isTrue);
      await indexedDbBackendSettled(backend);
      for (final object in defaultStackStore.objects) {
        expect(
          await backend.read(object.key),
          hasLength(object.size),
          reason: object.key,
        );
      }
      await indexedDbBackendSettled(backend);
      expect(await _dumpOf(name), orderedEquals(before));
      expect(notices, isEmpty, reason: 'the drain and the rung are silent');
    });

    test('the cellar layer: patchMetadata throws readable, and a lifecycle '
        'pass and its state record change nothing', () async {
      final name = await _seededAndRaised('cellar_mark_cellar_${_databases++}');
      final before = await _dumpOf(name);
      final backend = endsWithTest(IndexedDbBackend(databaseName: name));
      final cellar = Cellar.withBackends({
        'default': backend,
      }, defaultBucket: 'default');
      addTearDown(cellar.dispose);
      await cellar.open();
      await expectLater(
        cellar.patchMetadata('k', set: {'a': 'b'}),
        throwsA(
          isA<IncompatibleStoreError>().having(
            (error) => error.readable,
            'readable',
            isTrue,
          ),
        ),
      );
      await cellar.runLifecycle();
      await indexedDbBackendSettled(backend);
      expect(await _dumpOf(name), orderedEquals(before));
    });

    test(
      'a mark raised to writer 1 and the version raised by one, while a tab is '
      'open, makes that tab read only',
      () async {
        final name = 'cellar_mark_open_tab_${_databases++}';
        final tab = IndexedDbBackend(databaseName: name);
        addTearDown(tab.dispose);
        await tab.write('k', Uint8List.fromList([1, 2, 3]));
        final access = tab.capabilities.storeAccess!;
        expect(access.access, StoreAccess.free);

        final raised = (await _markOf(name))..['writer'] = 1;
        final next = nextRepairOf(databaseVersionOf(indexedDbSchemaVersion));
        await _raiseMark(name, next, raised);

        expect(await tab.read('k'), orderedEquals([1, 2, 3]));
        expect(access.access, StoreAccess.readOnlyByNewerBuild);
        await expectLater(
          tab.write('k2', Uint8List.fromList([9])),
          throwsA(
            isA<IncompatibleStoreError>().having(
              (error) => error.readable,
              'readable',
              isTrue,
            ),
          ),
        );
        expect(await tab.head('k2'), isNull);
        expect(await tab.read('k'), orderedEquals([1, 2, 3]));
      },
    );

    for (final gone in [false, true]) {
      test('the end of read-only is told once, however many backends read the '
          'mark, and changes work again, the mark gone $gone', () async {
        final name = await _seededAndRaised('cellar_mark_ends_${_databases++}');
        final a = IndexedDbBackend(databaseName: name);
        final b = IndexedDbBackend(databaseName: name);
        final heard = <StoreAccess>[];
        final subscription = a.capabilities.storeAccess!.changes.listen(
          heard.add,
        );
        addTearDown(() async {
          await subscription.cancel();
          await a.dispose();
          await b.dispose();
        });
        await a.read('k');
        await b.read('k');
        expect(heard, [StoreAccess.readOnlyByNewerBuild]);
        expect(
          a.capabilities.storeAccess!.access,
          StoreAccess.readOnlyByNewerBuild,
        );

        final allowed = (await _markOf(name))..remove('writer');
        final next = nextRepairOf(
          nextRepairOf(databaseVersionOf(indexedDbSchemaVersion)),
        );
        await _raiseMark(name, next, gone ? null : allowed);
        await a.write('k2', _bytes(9));
        await b.write('k3', _bytes(8));

        expect(heard, [StoreAccess.readOnlyByNewerBuild, StoreAccess.free]);
        expect(a.capabilities.storeAccess!.access, StoreAccess.free);
        expect(await a.read('k3'), _bytes(8));
      });
    }

    test('a cellar tells its app when read-only ends', () async {
      final name = await _seededAndRaised('cellar_mark_facade_${_databases++}');
      final backend = IndexedDbBackend(databaseName: name);
      addTearDown(backend.dispose);
      final cellar = Cellar.withBackends({
        'main': backend,
      }, defaultBucket: 'main');
      addTearDown(cellar.dispose);
      final heard = <StoreAccess>[];
      final subscription = cellar.storeAccessChanges.listen(heard.add);
      addTearDown(subscription.cancel);
      await cellar.open();
      await cellar.read('k');
      final allowed = (await _markOf(name))..remove('writer');
      await _raiseMark(
        name,
        nextRepairOf(nextRepairOf(databaseVersionOf(indexedDbSchemaVersion))),
        allowed,
      );
      await cellar.write('k2', _bytes(9));
      await eventLoopTurn();
      expect(heard, [StoreAccess.readOnlyByNewerBuild, StoreAccess.free]);
      expect(cellar.storeAccess, StoreAccess.free);
    });

    test('a mark whose writer is above this build, found at open, reads and '
        'changes nothing', () async {
      final name = 'cellar_mark_writer_${_databases++}';
      final seed = IndexedDbBackend(databaseName: name);
      await seed.write('k', Uint8List.fromList([1, 2, 3]));
      await seed.dispose();

      final raised = (await _markOf(name))..['writer'] = 1;
      await rawPut(name, 'reserved', 'format'.toJS, raised.jsify()!);

      final backend = IndexedDbBackend(databaseName: name);
      addTearDown(backend.dispose);
      expect(await backend.read('k'), orderedEquals([1, 2, 3]));
      await expectLater(
        backend.write('k2', Uint8List.fromList([9])),
        throwsA(
          isA<IncompatibleStoreError>().having(
            (error) => error.readable,
            'readable',
            isTrue,
          ),
        ),
      );
      expect(await backend.head('k2'), isNull);
    });
  });
}
