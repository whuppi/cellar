/// Etags and conditions of IndexedDB and of the chunk layer over it, in a
/// real browser: two instances on one database, a store written before
/// etags existed, and the etag of every record. Invoked ONLY by the web
/// runner.
library;

import 'dart:async';
import 'dart:js_interop';
import 'dart:typed_data';

import 'package:cellar/cellar_lowlevel.dart';
import 'package:cellar/src/core/reserved_metadata.dart';
import 'package:test/test.dart';
import 'package:web/web.dart' as web;

import '../../batteries/chunked_swap_battery.dart';
import '../../harness/hold.dart';
import '../../harness/timeouts.dart';

var _databases = 0;

/// The raw store of an [IndexedDbBackend], with a hold before its steps and a
/// hook after a read of a manifest.
final class _HeldStore extends ForwardingBackend implements ChunkStore {
  _HeldStore(super.inner) : _store = inner.capabilities.chunkStore!;

  final ChunkStore _store;

  Hold? _hold;
  Future<void> Function()? _afterManifestHead;
  bool failEveryCheck = false;
  int failedChecks = 0;

  Hold holdNextApply() => _hold = Hold();

  void afterNextManifestHead(Future<void> Function() action) =>
      _afterManifestHead = action;

  @override
  BackendCapabilities get capabilities => BackendCapabilities(
    volumes: null,
    chunkStore: this,
    mover: null,
    storedBytes: null,
    conditions: true,
    otherWriters: null,
    verifier: null,
    materializer: null,
    persistence: null,
  );

  @override
  Future<ObjectInfo?> head(String key) async {
    final info = await super.head(key);
    final hook = _afterManifestHead;
    if (hook != null && key.endsWith(ChunkedBackend.manifestSuffix)) {
      _afterManifestHead = null;
      await hook();
    }
    return info;
  }

  @override
  Future<List<String>> listKeys(String prefix, {String? after, int? limit}) =>
      _store.listKeys(prefix, after: after, limit: limit);

  @override
  Future<void> applyAtomically({
    required Map<String, ({Uint8List bytes, WriteOptions options})> puts,
    required List<String> deletes,
    List<String> absent = const [],
    String? noManifestUnder,
    String? unlessExists,
    Map<String, DateTime> writtenAt = const {},
    Map<String, String?> unchanged = const {},
    List<String> present = const [],
  }) async {
    final hold = _hold;
    if (hold != null) {
      _hold = null;
      await hold.arrive();
    }
    if (failEveryCheck && unchanged.isNotEmpty) {
      failedChecks++;
      throw PreconditionFailedError(
        unchanged.keys.first,
        expected: unchanged.values.first,
        actual: 'changed-by-another',
      );
    }
    await _store.applyAtomically(
      puts: puts,
      deletes: deletes,
      absent: absent,
      noManifestUnder: noManifestUnder,
      unlessExists: unlessExists,
      writtenAt: writtenAt,
      unchanged: unchanged,
      present: present,
    );
  }

  @override
  Future<void> changeMetadata(
    String key,
    ({String? contentType, Map<String, String> metadata}) Function(
      String? contentType,
      Map<String, String> metadata,
    )
    change, {
    String? ifMatch,
  }) => _store.changeMetadata(key, change, ifMatch: ifMatch);
}

/// Two layers on one database: the first is a chunk layer over the raw store
/// of an `IndexedDbBackend` with holds in front of its steps, the second an
/// `IndexedDbBackend` of its own on the same database name.
SwapStack _indexedDbSwapStack() {
  final name = 'cellar_swap_${_databases++}';
  final owner = IndexedDbBackend(databaseName: name, chunkSize: 64);
  final store = _HeldStore(owner.inner);
  final a = ChunkedBackend(
    inner: store,
    chunkSize: 64,
    coordination: owner.coordination,
  );
  final b = IndexedDbBackend(databaseName: name, chunkSize: 64);
  return (
    a: a,
    b: b,
    records: () async =>
        (await owner.inner.capabilities.chunkStore!.listKeys('')).toSet(),
    close: () async {
      await a.dispose();
      await b.dispose();
      await owner.dispose();
    },
    holdNextWrite: store.holdNextApply,
    plant: (recordKey) => owner.inner.write(recordKey, _bytes(8, 5)),
    holdNextDelete: store.holdNextApply,
    holdNextMetadata: null,
    failEveryCheck: () => store.failEveryCheck = true,
    failedChecks: () => store.failedChecks,
    afterNextManifestRead: store.afterNextManifestHead,
    moves: true,
  );
}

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
    Uint8List.fromList(List.generate(length, (i) => (i * 7 + salt) % 256));

/// Etags and conditions in IndexedDB, and two instances on one database.
void runIndexedDbConditionsBattery() {
  runChunkedSwapStacks({'over IndexedDbBackend': _indexedDbSwapStack});

  group('IndexedDB etags', () {
    test('a store written before etags reads with an etag that starts '
        'with t, and takes an ifMatch write that gives it an r etag', () async {
      final name = 'cellar_without_etag_${_databases++}';
      final idb = IndexedDbBackend(databaseName: name, chunkSize: 64);
      addTearDown(idb.dispose);
      expect(await idb.head('absent'), isNull);
      final body = _bytes(50, 3);
      final writtenAt = DateTime.utc(2024, 5, 6, 7, 8, 9);
      await _rawPut(
        name,
        'k${ChunkedBackend.generationPrefix}0${ChunkedBackend.chunkPrefix}0',
        _withoutEtag(body, const {}, writtenAt),
      );
      await _rawPut(
        name,
        'k${ChunkedBackend.manifestSuffix}',
        _withoutEtag(Uint8List(0), {
          metaGeneration: '0',
          metaChunkCount: '1',
          metaTotalSize: '${body.length}',
        }, writtenAt),
      );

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
      expect(now.etag, matches(RegExp(r'^r[0-9a-f]{24}$')));
      expect(await idb.read('k'), _bytes(70, 4));
      await expectLater(
        idb.write('k', _bytes(10, 5), WriteOptions(ifMatch: old.etag)),
        throwsA(
          isA<PreconditionFailedError>()
              .having((e) => e.expected, 'expected', old.etag)
              .having((e) => e.actual, 'actual', now.etag),
        ),
      );
    });

    test('a store without etags takes a metadata change under its t etag, '
        'and a delete under it', () async {
      final name = 'cellar_without_etag_${_databases++}';
      final idb = IndexedDbBackend(databaseName: name, chunkSize: 64);
      addTearDown(idb.dispose);
      expect(await idb.head('absent'), isNull);
      final writtenAt = DateTime.utc(2024, 5, 6, 7, 8, 9);
      for (final key in ['m', 'd']) {
        await _rawPut(
          name,
          '$key${ChunkedBackend.generationPrefix}0${ChunkedBackend.chunkPrefix}0',
          _withoutEtag(_bytes(10, 1), const {}, writtenAt),
        );
        await _rawPut(
          name,
          '$key${ChunkedBackend.manifestSuffix}',
          _withoutEtag(Uint8List(0), {
            metaGeneration: '0',
            metaChunkCount: '1',
            metaTotalSize: '10',
          }, writtenAt),
        );
      }

      final changed = (await idb.head('m'))!.etag;
      await idb.replaceMetadata('m', metadata: {'x': '1'}, ifMatch: changed);
      expect((await idb.head('m'))!.metadata, {'x': '1'});
      expect((await idb.head('m'))!.etag, isNot(changed));

      await idb.delete('d', ifMatch: (await idb.head('d'))!.etag);
      expect(await idb.head('d'), isNull);
    });

    test('the etag of a raw record changes on every put and every '
        'metadata change, over a thousand puts of one key', () async {
      final idb = IndexedDbBackend(
        databaseName: 'cellar_versions_${_databases++}',
      );
      addTearDown(idb.dispose);
      final raw = idb.inner;
      final seen = <String>{};
      for (var i = 0; i < 1000; i++) {
        await raw.write('k', _bytes(8, i));
        seen.add((await raw.head('k'))!.etag!);
        await raw.replaceMetadata('k', metadata: {'i': '$i'});
        seen.add((await raw.head('k'))!.etag!);
      }
      expect(seen, hasLength(2000));
      for (final etag in seen) {
        expect(etag, matches(RegExp(r'^r[0-9a-f]{24}$')));
      }
    }, timeout: t(10));

    test('an unconditional raw write reads nothing, and a conditional one '
        'checks inside its transaction', () async {
      final idb = IndexedDbBackend(
        databaseName: 'cellar_raw_conditions_${_databases++}',
      );
      addTearDown(idb.dispose);
      final raw = idb.inner;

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
