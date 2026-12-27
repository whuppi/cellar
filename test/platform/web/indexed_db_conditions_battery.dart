/// Etags and conditions of IndexedDB, in a real browser: a store written
/// before etags existed, and the etag of every record. Invoked ONLY by the
/// web suite.
library;

import 'dart:async';
import 'dart:js_interop';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/src/backends/indexed_db/indexed_db_backend_web.dart'
    show indexedDbBackendWithSeams;
import 'package:cellar/src/foundation/clock.dart' show Clock;
import 'package:cellar/src/testing/kit/list_all.dart';
import 'package:test/test.dart';
import 'package:web/web.dart' as web;

import '../../harness/bytes_by.dart';
import '../../harness/timeouts.dart';
import 'indexed_db_helpers.dart';

var _databases = 0;

/// Puts [record] at [key] of the object store of the database [name], with
/// no layer of this package in between: the way a release before etags
/// wrote its records.
Future<void> _rawPut(String name, String key, JSObject record) async {
  final opened = Completer<web.IDBDatabase>();
  final request = web.window.indexedDB.open(name);
  request.onsuccess = (web.Event _) {
    opened.complete(request.result as web.IDBDatabase);
  }.toJS;
  request.onerror = (web.Event _) {
    opened.completeError(StateError('the database did not open'));
  }.toJS;
  final db = await opened.future;
  final done = Completer<void>();
  final tx = db.transaction('files'.toJS, 'readwrite');
  tx.oncomplete = (web.Event _) {
    done.complete();
  }.toJS;
  tx.onerror = (web.Event _) {
    done.completeError(StateError('the put failed'));
  }.toJS;
  tx.objectStore('files').put(record, key.toJS);
  await done.future;
  db.close();
}

/// A record as a release before etags wrote it: no `rev`.
JSObject _withoutEtag(
  Uint8List body,
  Map<String, String> metadata,
  DateTime writtenAt,
) =>
    <String, Object?>{
          'body': body.toJS,
          'contentType': null,
          'metadata': metadata.map((k, v) => MapEntry(k, v.toJS)).jsify(),
          'writtenAt': writtenAt.millisecondsSinceEpoch.toJS,
        }.jsify()
        as JSObject;

Uint8List _bytes(int length, int salt) =>
    bytesBy(length, (i) => (i * 7 + salt) % 256);

/// Creates the database [name] as tag v1.0.0 did, so old-layout records can be
/// planted before any build opens it and builds its rung.
Future<String> _emptyStore(String name) async {
  await makeOldStore(name);
  return name;
}

/// Etags and conditions in IndexedDB.
/// A clock that stands still: every put of the test lands in one instant.
final class _FrozenClock implements Clock {
  const _FrozenClock();

  static final DateTime _at = DateTime.utc(2026);

  @override
  DateTime now() => _at;

  @override
  Duration monotonic() => Duration.zero;
}

void runIndexedDbConditionsBattery() {
  group('IndexedDB etags', () {
    test('a store written before etags reads with an etag that starts '
        'with t, and takes an ifMatch write that gives it an r etag', () async {
      final name = await _emptyStore('cellar_without_etag_${_databases++}');
      final body = _bytes(50, 3);
      final writtenAt = DateTime.utc(2024, 5, 6, 7, 8, 9);
      await _rawPut(name, 'k__g0__c0', _withoutEtag(body, const {}, writtenAt));
      await _rawPut(
        name,
        'k__manifest',
        _withoutEtag(Uint8List(0), {
          'generation': '0',
          'chunkCount': '1',
          'totalSize': '${body.length}',
        }, writtenAt),
      );

      final idb = IndexedDbBackend(databaseName: name);
      addTearDown(idb.dispose);
      expect(await idb.exists('absent'), isFalse);
      await waitForOldStoreDrained(name, idb);
      final old = (await idb.head('k'))!;
      expect(old.etag, 't${writtenAt.millisecondsSinceEpoch}');
      expect(await idb.read('k'), body);
      expect(
        (await idb.list('')).single.etag,
        old.etag,
        reason: 'list agrees with head',
      );

      await idb.write('k', _bytes(70, 4), WriteOptions(ifMatch: old.etag));

      final now = (await idb.head('k'))!;
      expect(now.etag, matches(RegExp(r'^r[0-9a-f]{32}$')));
      expect(await idb.read('k'), _bytes(70, 4));
      await expectLater(
        idb.write('k', _bytes(10, 5), WriteOptions(ifMatch: old.etag)),
        throwsA(
          isA<PreconditionFailedError>()
              .having((e) => e.expected, 'expected', old.etag)
              .having((e) => e.actual, 'actual', now.etag),
        ),
      );
    }, timeout: t(10));

    test('a store without etags takes a metadata change under its t etag, '
        'and a delete under it', () async {
      final name = await _emptyStore('cellar_without_etag_${_databases++}');
      final writtenAt = DateTime.utc(2024, 5, 6, 7, 8, 9);
      for (final key in ['m', 'd']) {
        await _rawPut(
          name,
          '${key}__g0__c0',
          _withoutEtag(_bytes(10, 1), const {}, writtenAt),
        );
        await _rawPut(
          name,
          '${key}__manifest',
          _withoutEtag(Uint8List(0), {
            'generation': '0',
            'chunkCount': '1',
            'totalSize': '10',
          }, writtenAt),
        );
      }

      final idb = IndexedDbBackend(databaseName: name);
      addTearDown(idb.dispose);
      expect(await idb.exists('absent'), isFalse);
      await waitForOldStoreDrained(name, idb);
      final changed = (await idb.head('m'))!.etag;
      await idb.replaceMetadata('m', metadata: {'x': '1'}, ifMatch: changed);
      expect((await idb.head('m'))!.metadata, {'x': '1'});
      expect((await idb.head('m'))!.etag, isNot(changed));

      await idb.delete('d', ifMatch: (await idb.head('d'))!.etag);
      expect(await idb.head('d'), isNull);
    }, timeout: t(10));

    test('the etag of a raw record changes on every put and every '
        'metadata change, with every put in one instant', () async {
      final idb = indexedDbBackendWithSeams(
        databaseName: 'cellar_versions_${_databases++}',
        clock: const _FrozenClock(),
      );
      addTearDown(idb.dispose);
      final raw = idb;
      final seen = <String>{};
      for (var i = 0; i < 64; i++) {
        await raw.write('k', _bytes(8, i));
        seen.add((await raw.head('k'))!.etag!);
        await raw.replaceMetadata('k', metadata: {'i': '$i'});
        seen.add((await raw.head('k'))!.etag!);
      }
      expect(seen, hasLength(128));
      for (final etag in seen) {
        expect(etag, matches(RegExp(r'^r[0-9a-f]{32}$')));
      }
    }, timeout: t(10));

    test('an unconditional raw write reads nothing, and a conditional one '
        'checks inside its transaction', () async {
      final idb = IndexedDbBackend(
        databaseName: 'cellar_raw_conditions_${_databases++}',
      );
      addTearDown(idb.dispose);
      final raw = idb;

      await raw.write('k', _bytes(4, 1), const WriteOptions(ifAbsent: true));
      await expectLater(
        raw.write('k', _bytes(4, 2), const WriteOptions(ifAbsent: true)),
        throwsA(isA<PreconditionFailedError>()),
      );
      final etag = (await raw.head('k'))!.etag;
      await raw.write('k', _bytes(4, 3), WriteOptions(ifMatch: etag));
      await expectLater(
        raw.write('k', _bytes(4, 4), WriteOptions(ifMatch: etag)),
        throwsA(isA<PreconditionFailedError>()),
      );
      await expectLater(
        raw.delete('absent', ifMatch: 'r0'),
        throwsA(
          isA<PreconditionFailedError>().having((e) => e.actual, 'a', isNull),
        ),
      );
      expect(await raw.read('k'), _bytes(4, 3));
    });

    test('a volume is no object: a delete with ifMatch on a key that is only a '
        'volume fails with no actual etag and leaves the volume', () async {
      final idb = IndexedDbBackend(
        databaseName: 'cellar_file_conditions_${_databases++}',
      );
      addTearDown(idb.dispose);
      await idb.capabilities.volumes!.create('engine');

      expect(await idb.head('engine'), isNull);
      await expectLater(
        idb.delete('engine', ifMatch: 'r0'),
        throwsA(
          isA<PreconditionFailedError>().having((e) => e.actual, 'a', isNull),
        ),
      );
      expect(await idb.capabilities.volumes!.keys(''), ['engine']);
    });
  });
}
