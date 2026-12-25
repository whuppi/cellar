/// The variant `no-blob-put` (plan 15, section 2): a browser that refuses to store
/// a Blob value. A 2.0.0 writer stores a full part as a Blob where the browser
/// stores Blobs, and nothing else; here it stores none, so a write that needs a
/// full part fails with the browser's own error, and the object it would replace
/// stays whole. Run by `web_no_blob_put_runner_test.dart` only.
library;

import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:test/test.dart';

import 'indexed_db_helpers.dart';

var _databases = 0;

const _mebibyte = 1024 * 1024;

/// Registers the three `no-blob-put` cases.
void runNoBlobPutBattery() {
  group('no-blob-put: the browser refuses a Blob value', () {
    test('an object up to the inline limit is stored and read', () async {
      final name = 'cellar_no_blob_small_${_databases++}';
      final backend = IndexedDbBackend(databaseName: name);
      addTearDown(backend.dispose);
      final small = Uint8List.fromList(List.generate(1024, (i) => i % 251));

      await backend.write('k', small);

      expect(await backend.read('k'), orderedEquals(small));
    });

    test('a write that needs a full part throws WriteError with the browser '
        'error, and the object it would replace stays whole', () async {
      final name = 'cellar_no_blob_refused_${_databases++}';
      final backend = IndexedDbBackend(databaseName: name);
      addTearDown(backend.dispose);
      final small = Uint8List.fromList(List.generate(1024, (i) => i % 241));
      await backend.write('k', small);

      await expectLater(
        backend.write('k', Uint8List(5 * _mebibyte)),
        throwsA(
          isA<WriteError>().having((error) => error.cause, 'cause', isNotNull),
        ),
      );

      expect(await backend.read('k'), orderedEquals(small));
    });

    test('nothing the refused write began is left after a sweep', () async {
      final name = 'cellar_no_blob_sweep_${_databases++}';
      final backend = IndexedDbBackend(databaseName: name);
      addTearDown(backend.dispose);
      final small = Uint8List.fromList(List.generate(1024, (i) => i % 239));
      await backend.write('k', small);
      await expectLater(
        backend.write('k', Uint8List(5 * _mebibyte)),
        throwsA(isA<WriteError>()),
      );

      await backend.capabilities.leftovers!.sweep();

      expect(
        await rawAllKeys(name, 'parts'),
        hasLength(1),
        reason: 'the refused write left a part row behind',
      );
    });
  });
}
