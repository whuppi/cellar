/// The IndexedDB object row's optional `partSize` and its `lease`: a row
/// with a part size reads its parts at that size, and a row whose `lease` is not
/// its `generation` is corrupted. The rows are rewritten by plain IndexedDB
/// calls, the way a later build would write them.
library;

import 'dart:js_interop';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:test/test.dart';

import 'indexed_db_helpers.dart';

var _databases = 0;

const _mebibyte = 1024 * 1024;

/// Registers the tests of a row's `partSize` and `lease`.
void registerIndexedDbRowPartsTests() {
  group('IndexedDB row: partSize and lease', () {
    test('a row with partSize 1 MiB and four 1 MiB parts reads whole and by '
        'range', () async {
      final name = 'cellar_row_partsize_${_databases++}';
      final bytes = Uint8List(4 * _mebibyte);
      for (var i = 0; i < bytes.length; i++) {
        bytes[i] = i % 251;
      }
      final backend = IndexedDbBackend(databaseName: name);
      addTearDown(backend.dispose);
      await backend.write('k', bytes);

      final record = (await rawObjectRecord(name, 'k'))!;
      final generation = record['generation']! as String;
      await rawDeletePart(name, 'k', generation, 0);
      for (var i = 0; i < 4; i++) {
        await rawPutPart(
          name,
          'k',
          generation,
          i,
          Uint8List.sublistView(bytes, i * _mebibyte, (i + 1) * _mebibyte),
        );
      }
      record['partSize'] = _mebibyte;
      record['partCount'] = 4;
      await rawPut(name, 'objects', 'k'.toJS, record.jsify() as JSObject);

      expect(await backend.read('k'), orderedEquals(bytes));
      expect(
        await backend.readRange('k', start: _mebibyte - 10, length: 20),
        orderedEquals(bytes.sublist(_mebibyte - 10, _mebibyte + 10)),
      );
    });

    test('a full part stored as bytes, not a Blob, reads back whole', () async {
      final name = 'cellar_row_bytes_part_${_databases++}';
      final bytes = Uint8List(4 * _mebibyte);
      for (var i = 0; i < bytes.length; i++) {
        bytes[i] = i % 241;
      }
      final backend = IndexedDbBackend(databaseName: name);
      addTearDown(backend.dispose);
      await backend.write('k', bytes);

      final record = (await rawObjectRecord(name, 'k'))!;
      final generation = record['generation']! as String;
      await rawDeletePart(name, 'k', generation, 0);
      await rawPut(
        name,
        'parts',
        <JSAny>['k'.toJS, generation.toJS, 0.toJS].toJS,
        bytes.toJS,
      );

      expect(await backend.read('k'), orderedEquals(bytes));
    });

    test(
      'a row whose lease differs from its generation is corrupted',
      () async {
        final name = 'cellar_row_lease_${_databases++}';
        final backend = IndexedDbBackend(databaseName: name);
        addTearDown(backend.dispose);
        await backend.write('k', Uint8List.fromList([1, 2, 3]));

        final record = (await rawObjectRecord(name, 'k'))!;
        record['lease'] = 'not-the-generation';
        await rawPut(name, 'objects', 'k'.toJS, record.jsify() as JSObject);

        await expectLater(
          backend.read('k'),
          throwsA(isA<CorruptedObjectError>()),
        );
      },
    );
  });
}
