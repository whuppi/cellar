/// A damaged object of the 1.0.0 layout harms nothing but itself, as one of the
/// current layout. The conformance kit's checks run over it, and the tests here
/// hold what they cannot see: which old rows stay, and the drain.
library;

import 'dart:convert';
import 'dart:js_interop';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/src/backends/indexed_db/indexed_db_backend_web.dart'
    show indexedDbBackendSettled;
import 'package:test/test.dart';

import '../../batteries/damaged_record_battery.dart'
    show runDamagedObjectChecks;
import '../../harness/damageable_store.dart';
import '../../harness/test_scoped_store.dart';
import '../../harness/timeouts.dart';
import 'indexed_db_helpers.dart';

var _databases = 0;

Uint8List _bytes(String text) => Uint8List.fromList(utf8.encode(text));

Matcher _damaged(String key) =>
    throwsA(isA<CorruptedObjectError>().having((e) => e.key, 'key', key));

/// Plants a damaged 1.0.0 object in a store, and names the rows of one at `bad`.
typedef _Plant = ({
  List<String> rows,
  Future<void> Function(String db, String key) plant,
});

final _writtenAt = DateTime.utc(2024, 5, 6, 7, 8, 9);

final Map<String, _Plant> _shapes = {
  'a plain record whose body is no bytes': (
    rows: ['bad'],
    plant: (db, key) => rawPut(
      db,
      'files',
      key.toJS,
      <String, Object?>{
        'body': 'not bytes',
        'contentType': null,
        'metadata': <String, Object?>{},
        'writtenAt': _writtenAt.millisecondsSinceEpoch,
      }.jsify()!,
    ),
  ),
  'a plain record with a time that no DateTime holds': (
    rows: ['bad'],
    plant: (db, key) => rawPut(
      db,
      'files',
      key.toJS,
      <String, Object?>{
        'body': _bytes('old'),
        'contentType': null,
        'metadata': <String, Object?>{},
        'writtenAt': 8640000000000001,
      }.jsify()!,
    ),
  ),
  'a manifest with no time': (
    rows: ['bad__g0__c0', 'bad__manifest'],
    plant: (db, key) async {
      await plantPlainOldRecord(db, '${key}__g0__c0', _bytes('old'));
      await rawPut(
        db,
        'files',
        '${key}__manifest'.toJS,
        <String, Object?>{
          'body': '',
          'metadata': <String, Object?>{
            'generation': '0',
            'chunkCount': '1',
            'totalSize': '3',
          },
        }.jsify()!,
      );
    },
  ),
};

/// Registers the group.
void registerIndexedDbDamagedOldTests() {
  for (final MapEntry(key: label, value: shape) in _shapes.entries) {
    // What every backend promises is the kit's list, run with the object at the
    // key damaged in the old layout.
    group('damaged 1.0.0 object, $label, by the kit:', () {
      runDamagedObjectChecks(() async {
        final name = 'cellar_damaged_old_${_databases++}';
        // A chunk row that no manifest names is in no listing and never moves,
        // so the store keeps its reader of the old layout.
        await makeOldStore(name);
        await plantPlainOldRecord(name, 'keep__g0__c0', _bytes('kept'));
        return damageable(endsWithTest(IndexedDbBackend(databaseName: name)), (
          key,
        ) async {
          await rawDelete(name, 'objects', key.toJS);
          await shape.plant(name, key);
        });
      });
    });

    group('damaged 1.0.0 object, $label:', () {
      late String name;
      late IndexedDbBackend backend;

      setUp(() async {
        name = 'cellar_damaged_old_${_databases++}';
        await makeOldStore(name);
        await plantPlainOldRecord(name, 'good', _bytes('good'));
        await shape.plant(name, 'bad');
        backend = IndexedDbBackend(databaseName: name);
        addTearDown(backend.dispose);
      });

      Future<List<String>> left() async => [
        for (final row in await rawStringKeys(name, 'files'))
          if (shape.rows.contains(row)) row,
      ];

      for (final settled in [false, true]) {
        test('a listing keeps its entry and the others, the drain ended '
            '$settled', () async {
          if (settled) {
            await backend.exists('good');
            await indexedDbBackendSettled(backend);
          }
          for (final withInfo in [false, true]) {
            for (final limit in [1, 10]) {
              final entries = <ObjectEntry>[];
              String? cursor;
              do {
                final page = await backend.listPage(
                  '',
                  cursor: cursor,
                  limit: limit,
                  withInfo: withInfo,
                );
                entries.addAll(page.entries);
                cursor = page.cursor;
              } while (cursor != null);
              expect(entries.map((e) => e.key), ['bad', 'good']);
              expect(entries.first.info, isNull);
              expect(entries.last.info?.key, withInfo ? 'good' : null);
              expect(entries.last.storedBytes, 4);
            }
          }
          await expectLater(backend.head('bad'), _damaged('bad'));
          expect(await backend.exists('bad'), isTrue);
        }, timeout: t(30));
      }

      test('delete removes it and its rows', () async {
        await backend.delete('bad');
        expect(await backend.exists('bad'), isFalse);
        expect(await backend.head('bad'), isNull);
        expect(await left(), isEmpty);
        expect(await backend.read('good'), _bytes('good'));
      }, timeout: t(30));

      test('deletePrefix and clear remove it', () async {
        await backend.deletePrefix('b');
        expect(await left(), isEmpty);
        expect(await backend.exists('bad'), isFalse);
        await backend.capabilities.clearer!.clear();
        expect((await backend.listPage('', limit: 10)).entries, isEmpty);
      }, timeout: t(30));

      final writes = <String, Future<void> Function()>{
        'write': () => backend.write('bad', _bytes('fresh')),
        'writeStream': () =>
            backend.writeStream('bad', Stream.value(_bytes('fresh'))),
      };
      for (final MapEntry(key: call, value: write) in writes.entries) {
        test('$call replaces it, and its rows go', () async {
          await write();

          expect(await backend.read('bad'), _bytes('fresh'));
          expect(await left(), isEmpty);
        }, timeout: t(30));
      }

      test('copy onto it replaces it', () async {
        await backend.copy('good', 'bad');
        expect(await backend.read('bad'), _bytes('good'));
        expect(await left(), isEmpty);
      }, timeout: t(30));

      test('move onto it replaces it', () async {
        await backend.capabilities.mover!.move('good', 'bad');
        expect(await backend.read('bad'), _bytes('good'));
        expect(await backend.exists('good'), isFalse);
        expect(await left(), isEmpty);
      }, timeout: t(30));
    });
  }
}
