/// The etag law (plan 11): work cellar does by itself never changes an etag. A
/// 1.0.0 object's etag, read before the drain moves it, is the etag the object
/// has after the move, and a conditional call made with it after the drain
/// succeeds.
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart';
import 'package:cellar/src/backends/indexed_db/indexed_db_backend_web.dart'
    show
        indexedDbBackendHoldsOlderObjects,
        indexedDbBackendOpening,
        indexedDbBackendSettled;
import 'package:test/test.dart';

import 'package:cellar/src/backends/indexed_db/format/old_objects_engine.dart'
    show debugBeforeDrain;
import 'package:cellar/src/backends/indexed_db/store/object_changes.dart'
    show debugAfterDeleteLookup, debugBeforeDeleteLookup;

import '../../harness/faulty_backend.dart';
import '../../harness/in_memory_backend.dart';
import '../../harness/timeouts.dart';
import 'indexed_db_helpers.dart';

var _databases = 0;

/// Registers the etag-law tests of IndexedDB.
void registerIndexedDbRowEtagTests() {
  group('IndexedDB etag law: the drain keeps every etag', () {
    test('a 1.0.0 object keeps its etag through the drain, and conditional '
        'calls made with it after the drain succeed', () async {
      final name = 'cellar_row_etag_${_databases++}';
      final bytes = Uint8List.fromList([4, 5, 6]);
      await makeOldStore(name);
      await plantOldChunkedObject(name, 'k', bytes);

      final notices = <String>[];
      final backend = IndexedDbBackend(
        databaseName: name,
        onNotice: (notice) => notices.add(notice.message),
      );
      addTearDown(backend.dispose);
      // The first operation starts the drain, so the hook is set before it.
      var drainStarted = false;
      debugBeforeDrain = () async {
        drainStarted = true;
      };
      addTearDown(() => debugBeforeDrain = null);
      final before = (await backend.head('k'))!.etag!;
      await indexedDbBackendOpening(backend);
      expect(
        indexedDbBackendHoldsOlderObjects(backend),
        isTrue,
        reason: 'no rung',
      );
      await indexedDbBackendSettled(backend);
      expect(drainStarted, isTrue, reason: 'the drain never reached its hook');
      expect(
        await rawAllKeys(name, 'files'),
        isEmpty,
        reason: 'the drain did not move k; notices: $notices',
      );

      expect(
        (await backend.head('k'))!.etag,
        before,
        reason: 'the drain changed the etag of an object nobody changed',
      );
      await backend.write(
        'k',
        Uint8List.fromList([7]),
        WriteOptions(ifMatch: before),
      );
      expect(await backend.read('k'), orderedEquals([7]));
    }, timeout: t(40));

    test(
      'a delete made with the etag read before the drain succeeds',
      () async {
        final name = 'cellar_row_etag_delete_${_databases++}';
        await makeOldStore(name);
        await plantOldChunkedObject(name, 'k', Uint8List.fromList([8]));

        final backend = IndexedDbBackend(databaseName: name);
        addTearDown(backend.dispose);
        final before = (await backend.head('k'))!.etag!;
        await indexedDbBackendOpening(backend);
        await indexedDbBackendSettled(backend);

        await backend.delete('k', ifMatch: before);
        expect(await backend.head('k'), isNull);
      },
      timeout: t(40),
    );

    // A move that copies and then deletes on the etag it copied: the drain runs
    // whole between the two, before or after the delete has looked the key up.
    final moves = <(String, Future<Uint8List> Function(IndexedDbBackend))>[
      (
        'StorageScope.move without a mover',
        (backend) async {
          final faulty = FaultyBackend(backend);
          expect(faulty.capabilities.mover, isNull);
          final scope = StorageScope(faulty);
          await scope.move('k', 'moved');
          return scope.read('moved');
        },
      ),
      (
        'moveBucket',
        (backend) async {
          final cellar = Cellar.withBackends({
            'from': backend,
            'to': InMemoryBackend(),
          }, defaultBucket: 'from');
          await cellar.open();
          await cellar.moveBucket(fromBucket: 'from', toBucket: 'to');
          final bytes = await cellar.read('k', bucket: 'to');
          await cellar.dispose();
          return bytes;
        },
      ),
    ];
    for (final (label, move) in moves) {
      for (final beforeLookup in [true, false]) {
        test('$label succeeds when the drain finishes '
            '${beforeLookup ? 'before' : 'after'} its delete looks the key '
            'up', () async {
          final name = 'cellar_row_etag_move_${_databases++}';
          final bytes = Uint8List.fromList([1, 2, 3]);
          await makeOldStore(name);
          await plantOldChunkedObject(name, 'k', bytes);
          final drainGo = Completer<void>();
          debugBeforeDrain = () => drainGo.future;
          final backend = IndexedDbBackend(databaseName: name);
          var drained = false;
          Future<void> drain(String key) async {
            if (key != 'k' || drained) return;
            drained = true;
            expect(await rawAllKeys(name, 'files'), isNotEmpty);
            drainGo.complete();
            await indexedDbBackendSettled(backend);
            expect(await rawAllKeys(name, 'files'), isEmpty);
            expect(await rawObjectKeys(name), contains('k'));
          }

          if (beforeLookup) {
            debugBeforeDeleteLookup = drain;
          } else {
            debugAfterDeleteLookup = drain;
          }
          try {
            expect(await move(backend), bytes);
            expect(drained, isTrue, reason: 'the drain never ran');
            expect(await backend.exists('k'), isFalse);
          } finally {
            if (!drainGo.isCompleted) drainGo.complete();
            debugBeforeDrain = null;
            debugBeforeDeleteLookup = null;
            debugAfterDeleteLookup = null;
            await backend.dispose();
          }
        }, timeout: t(40));
      }
    }
  });
}
