/// The reserved space of the IndexedDB store (S1-S6): one
/// `reserved` store for every cellar row that is not an object or a part,
/// keyed by kind, skipped whole by every enumerating operation, with the
/// format mark and no refusal from anything else. Invoked ONLY by the web
/// suite.
library;

import 'dart:async';
import 'dart:js_interop';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart';
import 'package:cellar/src/backends/indexed_db/format/indexed_db_schema.dart'
    show indexedDbSchemaVersion;
import 'package:cellar/src/backends/indexed_db/whole_number.dart';
import 'package:cellar/src/core/cellar_version.dart';
import 'package:test/test.dart';
import 'package:web/web.dart' as web;

import '../../harness/timeouts.dart';
import 'indexed_db_helpers.dart';

var _databases = 0;

String _name(String label) => 'cellar_reserved_${label}_${_databases++}';

Uint8List _bytes(int n, [int salt = 0]) =>
    Uint8List.fromList([for (var i = 0; i < n; i++) (i * 3 + salt) % 251]);

Future<T> _withDb<T>(
  String name,
  Future<T> Function(web.IDBDatabase db) body,
) async {
  final opened = Completer<web.IDBDatabase>();
  final request = web.window.indexedDB.open(name);
  request.onsuccess = ((web.Event _) {
    if (!opened.isCompleted) {
      opened.complete(request.result as web.IDBDatabase);
    }
  }).toJS;
  request.onerror = ((web.Event _) {
    if (!opened.isCompleted) {
      opened.completeError(StateError('open $name failed'));
    }
  }).toJS;
  final db = await opened.future;
  try {
    return await body(db);
  } finally {
    db.close();
  }
}

Future<List<String>> _storeNames(String name) => _withDb(name, (db) async {
  final names = db.objectStoreNames;
  return [for (var i = 0; i < names.length; i++) names.item(i)!]..sort();
});

Future<int> _databaseVersion(String name) =>
    _withDb(name, (db) async => db.version);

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

Future<Object?> _reservedValue(String name, String key) async {
  final raw = await rawGet(name, 'reserved', key.toJS);
  return raw?.dartify();
}

Future<Map<String, Object?>> _reservedMap(String name, String key) async {
  final value = await _reservedValue(name, key);
  final map = value! as Map;
  return {for (final entry in map.entries) entry.key as String: entry.value};
}

Future<void> _putReserved(String name, String key, Object? value) =>
    _withDb(name, (db) async {
      final tx = db.transaction('reserved'.toJS, 'readwrite');
      tx.objectStore('reserved').put(value.jsify(), key.toJS);
      await _commit(tx);
    });

void runIndexedDbReservedSpaceBattery() {
  group('S1: one reserved store for every row that is not an object or a '
      'part', () {
    test('a fresh database holds exactly files, objects, parts and reserved, '
        'and the reserved store holds volumes, the commit counter and the '
        'format mark keyed by kind', () async {
      final name = _name('shape');
      final backend = IndexedDbBackend(databaseName: name);
      try {
        await backend.write('k', _bytes(8));
        await backend.capabilities.volumes!.create('db/a');
      } finally {
        await backend.dispose();
      }

      expect(await _storeNames(name), [
        'files',
        'objects',
        'parts',
        'reserved',
      ]);
      expect(await _databaseVersion(name), indexedDbSchemaVersion);

      final keys = await rawStringKeys(name, 'reserved');
      expect(keys, contains('commits'));
      expect(keys, contains('format'));
      expect(
        keys.where((k) => k.startsWith('volumes/')),
        contains('volumes/db/a'),
      );
      expect(
        keys.where((k) => k == 'k' || k.startsWith('db/')),
        isEmpty,
        reason: 'no object or volume row lies at the root of reserved',
      );

      final format = await _reservedMap(name, 'format');
      expect(format, {
        'v': indexedDbSchemaVersion,
        'born': indexedDbSchemaVersion,
        'writer': cellarVersion,
      });

      final volume = await _reservedMap(name, 'volumes/db/a');
      expect(volume['databaseName'], isA<String>());
    }, timeout: t(30));

    test(
      'a later version adds a kind with no database version change: a '
      'row of an unknown kind opens, is ignored, and stays byte for byte',
      () async {
        final name = _name('unknown_kind');
        final first = IndexedDbBackend(databaseName: name);
        try {
          await first.write('k', _bytes(8));
          await first.capabilities.volumes!.create('db/a');
        } finally {
          await first.dispose();
        }
        final stranger = <String, Object?>{
          'future': 'value',
          'nested': {'a': 1},
        };
        await _putReserved(name, 'futureKind/abc', stranger);

        final backend = IndexedDbBackend(databaseName: name);
        try {
          expect(await backend.exists('k'), isTrue);
          final page = await backend.listPage('', limit: 100);
          expect([for (final e in page.entries) e.key], ['k']);
          await backend.deletePrefix('');
          expect(await backend.exists('k'), isFalse);
          expect(await backend.capabilities.volumes!.keys(''), ['db/a']);
          await backend.capabilities.leftovers!.sweep();
        } finally {
          await backend.dispose();
        }

        expect(await _databaseVersion(name), indexedDbSchemaVersion);
        expect(await _reservedValue(name, 'futureKind/abc'), stranger);
      },
      timeout: t(30),
    );

    test(
      'the clearer clears every object, volume and reserved row, stranger '
      'included, and leaves a fresh store that a reopen treats as new',
      () async {
        final name = _name('clear');
        final backend = IndexedDbBackend(databaseName: name);
        try {
          await backend.write('k', _bytes(8));
          await backend.capabilities.volumes!.create('db/a');
        } finally {
          await backend.dispose();
        }
        await _putReserved(name, 'futureKind/abc', {'future': 'value'});

        final clearer = IndexedDbBackend(databaseName: name);
        try {
          await clearer.capabilities.clearer!.clear();
          expect([
            for (final e in (await clearer.listPage('', limit: 100)).entries)
              e.key,
          ], isEmpty);
          expect(await clearer.capabilities.volumes!.keys(''), isEmpty);
        } finally {
          await clearer.dispose();
        }
        expect(await rawStringKeys(name, 'reserved'), ['format']);
        expect(await _reservedMap(name, 'format'), {
          'v': indexedDbSchemaVersion,
          'born': indexedDbSchemaVersion,
          'writer': cellarVersion,
        });
        expect(await _databaseVersion(name), indexedDbSchemaVersion);
        expect(await rawStringKeys(name, 'files'), isEmpty);

        final reopened = IndexedDbBackend(databaseName: name);
        try {
          await reopened.write('k2', _bytes(4));
          expect(await reopened.read('k2'), _bytes(4));
        } finally {
          await reopened.dispose();
        }
      },
      timeout: t(30),
    );

    test(
      'the commit counter lives in the reserved store, never in objects',
      () async {
        final name = _name('commits');
        final backend = IndexedDbBackend(databaseName: name);
        try {
          await backend.write('k', _bytes(4));
        } finally {
          await backend.dispose();
        }
        expect(await rawStringKeys(name, 'objects'), ['k']);
        expect(wholeNumberOf(await _reservedValue(name, 'commits')), 1);
      },
      timeout: t(30),
    );
  });

  group('the writer record', () {
    test('a newer writer is a hint: the store opens, onNotice tells once per '
        'open, and no write takes the newer record back', () async {
      final name = _name('writer_newer');
      final seed = IndexedDbBackend(databaseName: name);
      try {
        await seed.write('k', _bytes(4));
      } finally {
        await seed.dispose();
      }
      await _putReserved(name, 'format', {
        'v': indexedDbSchemaVersion,
        'writer': '9.0.0',
      });

      final notices = <String>[];
      final backend = IndexedDbBackend(
        databaseName: name,
        onNotice: notices.add,
      );
      try {
        await backend.exists('missing');
        await backend.exists('missing');
        expect(notices, [newerWriterNotice('9.0.0')]);
        await backend.write('k2', _bytes(3));
        expect(await backend.read('k2'), _bytes(3));
      } finally {
        await backend.dispose();
      }
      expect(await _reservedMap(name, 'format'), {
        'v': indexedDbSchemaVersion,
        'writer': '9.0.0',
      });

      final secondNotices = <String>[];
      final second = IndexedDbBackend(
        databaseName: name,
        onNotice: secondNotices.add,
      );
      try {
        expect(await second.read('k'), _bytes(4));
        expect(secondNotices, [newerWriterNotice('9.0.0')]);
      } finally {
        await second.dispose();
      }
    }, timeout: t(30));

    test(
      'an older or absent writer is updated by a write, not by a read',
      () async {
        for (final row in [
          {'v': indexedDbSchemaVersion, 'writer': '1.0.0'},
          {'v': indexedDbSchemaVersion},
        ]) {
          final name = _name('writer_older');
          final seed = IndexedDbBackend(databaseName: name);
          try {
            await seed.write('k', _bytes(4));
          } finally {
            await seed.dispose();
          }
          await _putReserved(name, 'format', row);

          final reader = IndexedDbBackend(databaseName: name);
          try {
            await reader.exists('missing');
          } finally {
            await reader.dispose();
          }
          expect(await _reservedMap(name, 'format'), row);

          final writer = IndexedDbBackend(databaseName: name);
          try {
            await writer.write('k2', _bytes(3));
          } finally {
            await writer.dispose();
          }
          expect(await _reservedMap(name, 'format'), {
            'v': indexedDbSchemaVersion,
            'born': 1,
            'writer': cellarVersion,
          });
        }
      },
      timeout: t(30),
    );

    test('a rewrite keeps born and unknown fields', () async {
      final name = _name('writer_extra');
      final seed = IndexedDbBackend(databaseName: name);
      try {
        await seed.write('k', _bytes(4));
      } finally {
        await seed.dispose();
      }
      await _putReserved(name, 'format', {
        'v': indexedDbSchemaVersion,
        'born': 1,
        'writer': '1.0.0',
        'future': 'keep',
      });
      final writer = IndexedDbBackend(databaseName: name);
      try {
        await writer.write('k2', _bytes(3));
      } finally {
        await writer.dispose();
      }
      expect(await _reservedMap(name, 'format'), {
        'v': indexedDbSchemaVersion,
        'born': 1,
        'writer': cellarVersion,
        'future': 'keep',
      });
    }, timeout: t(30));
  });

  group('S5: no caller key can enter the reserved space', () {
    test(
      'keys naming the reserved store or the reserved rows are refused',
      () async {
        final name = _name('caller_key');
        final backend = IndexedDbBackend(databaseName: name);
        addTearDown(backend.dispose);
        final cellar = Cellar.withBackends({
          'main': backend,
        }, defaultBucket: 'main');
        await cellar.open();
        addTearDown(cellar.dispose);
        for (final key in [
          '.cellar',
          '.cellar/format',
          '.cellar/commits',
          '.cellar/volumes/db/a',
          '.cellar-state',
          'a/.cellar/b',
        ]) {
          await expectLater(
            cellar.write(key, _bytes(4)),
            throwsA(isA<InvalidKeyError>()),
            reason: key,
          );
        }
      },
      timeout: t(30),
    );
  });

  group('S6: refusal has one trigger, the format number', () {
    test('a format mark row above this build refuses the store with '
        'IncompatibleStoreError and changes nothing', () async {
      final name = _name('newer_format');
      final backend = IndexedDbBackend(databaseName: name);
      try {
        await backend.write('k', _bytes(4));
      } finally {
        await backend.dispose();
      }
      final newer = indexedDbSchemaVersion + 1;
      await _putReserved(name, 'format', {'v': newer});
      final rowBefore = await rawGet(name, 'reserved', 'format'.toJS);
      final kBefore = await rawGet(name, 'objects', 'k'.toJS);

      final again = IndexedDbBackend(databaseName: name);
      try {
        final refused = throwsA(
          isA<IncompatibleStoreError>()
              .having((e) => e.found, 'found', newer)
              .having((e) => e.opensOldest, 'opensOldest', 1)
              .having(
                (e) => e.opensNewest,
                'opensNewest',
                indexedDbSchemaVersion,
              ),
        );
        await expectLater(again.exists('k'), refused);
        await expectLater(again.read('k'), refused);
        await expectLater(again.write('k', _bytes(4)), refused);
        await expectLater(again.listPage('', limit: 10), refused);
      } finally {
        await again.dispose();
      }

      expect(await rawGet(name, 'reserved', 'format'.toJS), isNotNull);
      expect(await rawGet(name, 'objects', 'k'.toJS), isNotNull);
      expect(rowBefore, isNotNull);
      expect(kBefore, isNotNull);
      expect(await _reservedMap(name, 'format'), {'v': newer});
    }, timeout: t(30));
  });
}
