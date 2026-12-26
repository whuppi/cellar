/// `reserved/kept/<generation>` (P61): the parts of a generation that a row of
/// that name holds are never removed by a sweep, whatever the row's value; a
/// clear removes the row and the parts. A later build writes the row by plain
/// IndexedDB calls.
library;

import 'dart:js_interop';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:test/test.dart';

import 'indexed_db_helpers.dart';

var _databases = 0;

/// Registers the P61 tests of IndexedDB.
void registerIndexedDbRowKeptTests() {
  group('IndexedDB kept rows', () {
    test('a generation named by a kept row keeps its parts through a sweep, '
        'and a clear removes the row and the parts', () async {
      final name = 'cellar_row_kept_${_databases++}';
      final backend = IndexedDbBackend(databaseName: name);
      addTearDown(backend.dispose);
      await backend.write('k', Uint8List.fromList([1, 2, 3]));
      final generation =
          (await rawObjectRecord(name, 'k'))!['generation']! as String;
      await rawDelete(name, 'objects', 'k'.toJS);

      await rawPut(name, 'reserved', 'kept/$generation'.toJS, 'x'.toJS);
      await backend.capabilities.leftovers!.sweep(
        deletionNow: DateTime.utc(2100),
      );
      expect(
        await rawPartSizes(name, 'k', generation),
        isNotEmpty,
        reason: 'a sweep removed the parts of a kept generation',
      );

      await rawDelete(name, 'reserved', 'kept/$generation'.toJS);
      await backend.capabilities.leftovers!.sweep(
        deletionNow: DateTime.utc(2100),
      );
      expect(await rawPartSizes(name, 'k', generation), isEmpty);

      await rawPut(name, 'reserved', 'kept/$generation'.toJS, 'x'.toJS);
      await rawPutPart(name, 'k', generation, 0, Uint8List(4));
      await backend.capabilities.clearer!.clear();
      expect(await rawGet(name, 'reserved', 'kept/$generation'.toJS), isNull);
      expect(await rawPartSizes(name, 'k', generation), isEmpty);
    });
  });
}
