/// The repair of an IndexedDB database whose upgrade ran empty, or that a
/// browser made without its stores: each state is made with plain browser
/// calls, then a cellar backend must work on it. Invoked ONLY by the web suite.
library;

import 'dart:async';
import 'dart:js_interop';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/src/backends/indexed_db/format/indexed_db_schema.dart'
    show indexedDbSchemaVersion;
import 'package:cellar/src/backends/indexed_db/indexed_db_opening.dart';
import 'package:cellar/src/backends/indexed_db/store/idb_connection.dart'
    show debugBeforeFormatMark;
import 'package:test/test.dart';
import 'package:web/web.dart' as web;

import '../../harness/bytes_by.dart';
import '../../harness/real_time.dart';
import '../../harness/step_log.dart';
import '../../harness/timeouts.dart';
import 'indexed_db_fixture_loader.dart';
import 'new_tab_stand_in.dart' show upgradeToNewer;
import 'old_stores.dart';

var _repairDatabases = 0;

/// The four stores of the current schema.
const _wholeStores = ['files', 'objects', 'parts', 'reserved'];

/// Makes [name] at [version] with [stores] created and nothing else.
Future<void> _makeDatabase(String name, int version, List<String> stores) {
  final done = Completer<void>();
  final request = web.window.indexedDB.open(name, version);
  request.onupgradeneeded = ((web.Event _) {
    final db = request.result as web.IDBDatabase;
    for (final store in stores) {
      db.createObjectStore(store);
    }
  }).toJS;
  request.onsuccess = ((web.Event _) {
    (request.result as web.IDBDatabase).close();
    if (!done.isCompleted) done.complete();
  }).toJS;
  request.onerror = ((web.Event _) {
    if (!done.isCompleted) done.completeError(StateError('make $name'));
  }).toJS;
  return done.future.boundedStep(
    const Duration(seconds: 20),
    'the database $name is made at $version',
  );
}

/// Another tab's upgrade of [name] to [version] that deletes the `objects`
/// store, so the database is at [version] and lacks a store of its schema.
Future<void> _upgradeDroppingObjects(String name, int version) {
  final done = Completer<void>();
  final request = web.window.indexedDB.open(name, version);
  request.onupgradeneeded = ((web.Event _) {
    final db = request.result as web.IDBDatabase;
    if (db.objectStoreNames.contains('objects')) {
      db.deleteObjectStore('objects');
    }
  }).toJS;
  request.onsuccess = ((web.Event _) {
    (request.result as web.IDBDatabase).close();
    if (!done.isCompleted) done.complete();
  }).toJS;
  request.onerror = ((web.Event _) {
    if (!done.isCompleted) done.completeError(StateError('upgrade $name'));
  }).toJS;
  return done.future.boundedStep(
    const Duration(seconds: 20),
    'the upgrade of $name to $version',
  );
}

Uint8List _bytes(int length) => bytesBy(length, (i) => i % 256);

/// A backend on [name] works: it writes, reads back what it wrote, and the
/// name is neither superseded nor held.
Future<void> _worksOn(String name) async {
  final b = IndexedDbBackend(databaseName: name);
  try {
    await b
        .write('fresh', _bytes(7))
        .boundedStep(const Duration(seconds: 20), 'the write');
    final back = await b
        .read('fresh')
        .boundedStep(const Duration(seconds: 20), 'the read');
    expect(back, _bytes(7));
  } finally {
    await b.dispose();
  }
  expect(supersededOf(name), isNull, reason: 'nothing is superseded');
  expect(accessOfName(name), StoreAccess.free, reason: 'the store is free');
}

void _registerRepairStates() {
  test('a repair that waits for another tab says so, in its own words, and '
      'goes on when that tab lets go', () async {
    final name = 'cellar_repair_${_repairDatabases++}';
    await _makeDatabase(name, 2000, ['files']);
    // A connection that ignores `versionchange`, as one in a long transaction
    // does.
    final open = Completer<web.IDBDatabase>();
    final request = web.window.indexedDB.open(name);
    request.onsuccess = ((web.Event _) {
      open.complete(request.result as web.IDBDatabase);
    }).toJS;
    final holder = await open.future.boundedStep(
      const Duration(seconds: 20),
      'another tab opens the broken database',
    );
    final notices = <String>[];
    final b = IndexedDbBackend(
      databaseName: name,
      onNotice: (notice) => notices.add(notice.message),
    );
    addTearDown(b.dispose);
    final read = b.exists('k');
    await givenTime(
      const Duration(milliseconds: 1500),
      stays: 'the repair is held',
    );
    expect(accessOfName(name), StoreAccess.heldByOlderBuild);
    expect(notices, [contains('its repair waits')]);
    expect(notices.single, isNot(contains('older build')));
    holder.close();
    expect(
      await read.boundedStep(const Duration(seconds: 20), 'the read ends'),
      isFalse,
    );
    expect(accessOfName(name), StoreAccess.free);
  }, timeout: t(60));

  test('2000 with only files holding 1.0.0 objects: the old objects are read '
      'and the calls work', () async {
    final name = 'cellar_repair_${_repairDatabases++}';
    await _makeDatabase(name, 2000, ['files']);
    await plantStoreFixture(name, defaultStackStore);
    final b = IndexedDbBackend(databaseName: name);
    final one = defaultStackStore.aSmallOne;
    try {
      final small = await b
          .read(one.key)
          .boundedStep(const Duration(seconds: 20), 'the 1.0.0 object');
      expect(small, hasLength(one.size));
    } finally {
      await b.dispose();
    }
    await _worksOn(name);
  }, timeout: t(60));

  test('2000 with no store: the calls work', () async {
    final name = 'cellar_repair_${_repairDatabases++}';
    await _makeDatabase(name, 2000, []);
    await _worksOn(name);
  }, timeout: t(60));

  test('2000 with some of the stores: the calls work', () async {
    final name = 'cellar_repair_${_repairDatabases++}';
    await _makeDatabase(name, 2000, ['files', 'objects']);
    await _worksOn(name);
  }, timeout: t(60));

  test('2001 whole: the calls work', () async {
    final name = 'cellar_repair_${_repairDatabases++}';
    await _makeDatabase(name, 2001, _wholeStores);
    await _worksOn(name);
  }, timeout: t(60));

  test('2001 broken: the calls work after one repair', () async {
    final name = 'cellar_repair_${_repairDatabases++}';
    await _makeDatabase(name, 2001, ['files']);
    await _worksOn(name);
  }, timeout: t(60));

  test("1.0.0's version 1 without files: the calls work", () async {
    final name = 'cellar_repair_${_repairDatabases++}';
    await _makeDatabase(name, 1, []);
    await _worksOn(name);
  }, timeout: t(60));

  test('2999 broken is refused with a typed error, never a call that writes '
      'to the next schema', () async {
    final name = 'cellar_repair_${_repairDatabases++}';
    await _makeDatabase(name, 2999, ['files']);
    final b = IndexedDbBackend(databaseName: name);
    try {
      await expectLater(
        b
            .write('fresh', _bytes(7))
            .boundedStep(const Duration(seconds: 20), 'the refused write'),
        throwsA(isA<StoreOpenError>()),
      );
    } finally {
      await b.dispose();
    }
    expect(supersededOf(name), isNull);
  }, timeout: t(60));

  test(
    '3000 is superseded: the call is refused with IncompatibleStoreError',
    () async {
      final name = 'cellar_repair_${_repairDatabases++}';
      await _makeDatabase(name, 3000, _wholeStores);
      final b = IndexedDbBackend(databaseName: name);
      try {
        await expectLater(
          b
              .write('fresh', _bytes(7))
              .boundedStep(const Duration(seconds: 20), 'the refused write'),
          throwsA(isA<IncompatibleStoreError>()),
        );
      } finally {
        await b.dispose();
      }
      expect(supersededOf(name), isNotNull);
    },
    timeout: t(60),
  );

  test('two backends that repair at once both work', () async {
    final name = 'cellar_repair_${_repairDatabases++}';
    await _makeDatabase(name, 2000, ['files']);
    final first = IndexedDbBackend(databaseName: name);
    final second = IndexedDbBackend(databaseName: name);
    try {
      await Future.wait([
        first.write('a', _bytes(3)),
        second.write('b', _bytes(4)),
      ]).boundedStep(const Duration(seconds: 20), 'the two writes');
      expect(
        await first
            .read('b')
            .boundedStep(const Duration(seconds: 20), 'a read of the other'),
        _bytes(4),
      );
    } finally {
      await first.dispose();
      await second.dispose();
    }
    expect(supersededOf(name), isNull);
  }, timeout: t(60));

  test('a repair while a tab of the same build is open and idle: the tab works '
      'after it', () async {
    final name = 'cellar_repair_${_repairDatabases++}';
    await _makeDatabase(name, 2000, _wholeStores);
    final tab = IndexedDbBackend(databaseName: name);
    try {
      await tab
          .write('k', _bytes(5))
          .boundedStep(const Duration(seconds: 20), 'the first write');
      await _upgradeDroppingObjects(name, 2001);
      await tab
          .write('fresh', _bytes(7))
          .boundedStep(const Duration(seconds: 20), 'the write after repair');
      expect(
        await tab
            .read('fresh')
            .boundedStep(const Duration(seconds: 20), 'the read after repair'),
        _bytes(7),
      );
    } finally {
      await tab.dispose();
    }
    expect(supersededOf(name), isNull);
  }, timeout: t(60));

  test(
    'a repair while the tab is in a 9 MiB write: both tabs work after',
    () async {
      final name = 'cellar_repair_${_repairDatabases++}';
      await _makeDatabase(name, 2000, _wholeStores);
      final writer = IndexedDbBackend(databaseName: name);
      final other = IndexedDbBackend(databaseName: name);
      try {
        final big = writer
            .write('big', Uint8List(9 * 1024 * 1024))
            .then<void>((_) {}, onError: (Object _) {});
        final upgrade = _upgradeDroppingObjects(name, 2001);
        await Future.wait(
          [big, upgrade],
        ).boundedStep(const Duration(seconds: 30), 'the write and the upgrade');
        await other
            .write('after', _bytes(6))
            .boundedStep(const Duration(seconds: 20), 'the other tab writes');
        expect(
          await writer
              .read('after')
              .boundedStep(const Duration(seconds: 20), 'the writer reads'),
          _bytes(6),
        );
      } finally {
        await writer.dispose();
        await other.dispose();
      }
      expect(supersededOf(name), isNull);
    },
    timeout: t(60),
  );

  test('a call in flight in the other tab when the repair closes its '
      'connection ends, and the calls after it work', () async {
    final name = 'cellar_repair_${_repairDatabases++}';
    await _makeDatabase(name, 2000, _wholeStores);
    final seed = IndexedDbBackend(databaseName: name);
    await seed
        .write('k', _bytes(5))
        .boundedStep(const Duration(seconds: 20), 'the seed write');
    await seed.dispose();
    final reader = IndexedDbBackend(databaseName: name);
    try {
      final inFlight = reader
          .read('k')
          .then<void>((_) {}, onError: (Object _) {});
      final upgrade = _upgradeDroppingObjects(name, 2001);
      await Future.wait([inFlight, upgrade])
          .boundedStep(const Duration(seconds: 30), 'the read and the upgrade');
      await reader
          .write('fresh', _bytes(7))
          .boundedStep(const Duration(seconds: 20), 'the write after repair');
      expect(
        await reader
            .read('fresh')
            .boundedStep(const Duration(seconds: 20), 'the read after repair'),
        _bytes(7),
      );
    } finally {
      await reader.dispose();
    }
    expect(supersededOf(name), isNull);
  }, timeout: t(60));
}

/// Runs [upgrade] once, at the moment a connection's format mark is about to be
/// read, then lets the open go on.
void _upgradeBeforeMark(Future<void> Function() upgrade) {
  var fired = false;
  debugBeforeFormatMark = () async {
    if (fired) return;
    fired = true;
    await upgrade();
  };
}

void _registerRaceStates() {
  test('a worker upgrades to the next schema between an open and its format '
      'mark: the call is refused with the schema the browser found', () async {
    final name = 'cellar_repair_${_repairDatabases++}';
    await _makeDatabase(name, 2000, _wholeStores);
    _upgradeBeforeMark(() => upgradeToNewer(name));
    final b = IndexedDbBackend(databaseName: name);
    try {
      await expectLater(
        b
            .write('fresh', _bytes(7))
            .boundedStep(const Duration(seconds: 20), 'the refused write'),
        throwsA(
          isA<IncompatibleStoreError>().having(
            (error) => error.found,
            'found',
            indexedDbSchemaVersion + 1,
          ),
        ),
      );
    } finally {
      debugBeforeFormatMark = null;
      await b.dispose();
    }
    expect(supersededOf(name), isNotNull);
  }, timeout: t(60));

  test('a repair of the same schema lands between an open and its format mark: '
      'the calls work after it', () async {
    final name = 'cellar_repair_${_repairDatabases++}';
    await _makeDatabase(name, 2000, _wholeStores);
    _upgradeBeforeMark(() => _upgradeDroppingObjects(name, 2001));
    final b = IndexedDbBackend(databaseName: name);
    try {
      await b
          .write('fresh', _bytes(7))
          .boundedStep(const Duration(seconds: 20), 'the write after repair');
      expect(
        await b
            .read('fresh')
            .boundedStep(const Duration(seconds: 20), 'the read after repair'),
        _bytes(7),
      );
    } finally {
      debugBeforeFormatMark = null;
      await b.dispose();
    }
    expect(supersededOf(name), isNull);
  }, timeout: t(60));
}

/// Registers the repair tests of an IndexedDB database whose upgrade ran empty.
void runIndexedDbRepairBattery() {
  setUpAll(loadOldStores);
  group(
    'web: a database whose upgrade ran empty is repaired',
    _registerRepairStates,
  );
  group(
    'web: an upgrade that lands while a connection opens is never kept',
    _registerRaceStates,
  );
}
