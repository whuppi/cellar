/// The etag law (plan 11): work cellar does by itself never changes an etag. A
/// 1.0.0 object's etag, read before the drain moves it, is the etag the object
/// has after the move, and a conditional call made with it after the drain
/// succeeds.
library;

import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/src/backends/indexed_db/indexed_db_backend_web.dart'
    show
        indexedDbBackendHoldsOlderObjects,
        indexedDbBackendOpening,
        indexedDbBackendSettled;
import 'package:test/test.dart';

import '../../harness/timeouts.dart';

import 'package:cellar/src/backends/indexed_db/format/old_objects_engine.dart'
    show debugBeforeDrain;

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
        onNotice: notices.add,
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
  });
}
