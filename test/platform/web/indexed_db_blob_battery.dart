/// IndexedDB Blob-URL materialization — browser-only by nature: the
/// handles are Blob URLs served by the real browser, verified through
/// actual fetch(). Invoked ONLY by the web runner.
library;

import 'dart:async';
import 'dart:js_interop';
import 'dart:typed_data';

import 'package:cellar/cellar_lowlevel.dart';
import 'package:test/test.dart';
import 'package:web/web.dart' as web;

void runIndexedDbBlobBattery() {
  group('IndexedDbBackend materialize (Blob URL)', () {
    test('multi-chunk object round-trips through fetch()', () async {
      final backend = IndexedDbBackend(dbName: 'cellar_blob_roundtrip');
      addTearDown(backend.dispose);

      // 200 KiB at the 64 KiB default chunk size — four chunk records
      // assembled into one Blob.
      final data = Uint8List.fromList(
        List<int>.generate(200 * 1024, (i) => i & 0xFF),
      );
      await backend.write(
        'media/clip',
        data,
        const WriteOptions(contentType: 'application/octet-stream'),
      );

      final handle = await backend.materialize('media/clip');
      expect(handle.uri.scheme, 'blob');
      expect(handle.path, isNull);
      expect(handle.isSnapshot, isTrue);

      // Fetch the Blob URL back — proves the browser can actually serve
      // the assembled bytes, not just that a URL string exists.
      final response = await web.window
          .fetch(handle.uri.toString().toJS)
          .toDart;
      final buffer = await response.arrayBuffer().toDart;
      expect(buffer.toDart.asUint8List(), equals(data));

      await handle.release();
    });

    test('release revokes the Blob URL', () async {
      final backend = IndexedDbBackend(dbName: 'cellar_blob_revoke');
      addTearDown(backend.dispose);
      await backend.write('k', Uint8List.fromList([1, 2, 3]));

      final handle = await backend.materialize('k');
      await handle.release();

      // A revoked object URL fails to fetch.
      await expectLater(
        web.window.fetch(handle.uri.toString().toJS).toDart,
        throwsA(anything),
      );
    });

    test(
      'a chunk the manifest names and the store lost is corruption',
      () async {
        const dbName = 'cellar_blob_lost_chunk';
        final backend = IndexedDbBackend(dbName: dbName);
        addTearDown(backend.dispose);
        await backend.write(
          'media/clip',
          Uint8List.fromList(List<int>.generate(200 * 1024, (i) => i & 0xFF)),
        );
        final generation = (await backend.manifestFor(
          'media/clip',
        ))!.generation;
        await _deleteRecord(dbName, 'media/clip__g${generation}__c1');

        await expectLater(
          backend.read('media/clip'),
          throwsA(
            isA<CorruptedFileError>().having((e) => e.key, 'key', 'media/clip'),
          ),
        );
        await expectLater(
          backend.materialize('media/clip'),
          throwsA(
            isA<CorruptedFileError>().having((e) => e.key, 'key', 'media/clip'),
          ),
        );
      },
    );
  });
}

/// Deletes the record [key] from the bucket database [dbName], straight
/// through the browser, and waits for the transaction to commit.
Future<void> _deleteRecord(String dbName, String key) async {
  final opened = Completer<web.IDBDatabase>();
  final open = web.window.self.indexedDB.open(dbName);
  open.onsuccess = (web.Event event) {
    opened.complete(open.result as web.IDBDatabase);
  }.toJS;
  final db = await opened.future;
  try {
    final tx = db.transaction('files'.toJS, 'readwrite');
    final done = Completer<void>();
    tx.oncomplete = (web.Event event) {
      done.complete();
    }.toJS;
    tx.objectStore('files').delete(key.toJS);
    await done.future;
  } finally {
    db.close();
  }
}
