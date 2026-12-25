/// M16: a copy does not tear when its source is rewritten while it runs. The
/// copy pins the source's version before it reads that version's parts, so the
/// destination is the pinned version whole, and the source keeps its new one.
library;

import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/src/backends/indexed_db/store/object_transfers.dart'
    show debugBeforeCopyBody;
import 'package:test/test.dart';

import '../../harness/timeouts.dart';
import 'indexed_db_helpers.dart';

var _databases = 0;

/// Registers the M16 copy test of IndexedDB.
void registerIndexedDbRowCopyTests() {
  group('IndexedDB copy under a rewrite of its source', () {
    test('the destination is the version the copy pinned, whole, while the '
        'source keeps the rewrite', () async {
      final name = 'cellar_row_copy_tear_${_databases++}';
      final backend = IndexedDbBackend(databaseName: name);
      addTearDown(backend.dispose);
      final oldBytes = Uint8List(5 * 1024 * 1024)..fillRange(0, 5 * 1024 * 1024, 1);
      final newBytes = Uint8List(5 * 1024 * 1024)..fillRange(0, 5 * 1024 * 1024, 2);
      await backend.write('src', oldBytes);

      debugBeforeCopyBody = () async {
        debugBeforeCopyBody = null;
        await backend.write('src', newBytes);
      };
      addTearDown(() => debugBeforeCopyBody = null);

      await backend.copy('src', 'dst');

      expect(await backend.read('src'), orderedEquals(newBytes));
      expect(await backend.read('dst'), orderedEquals(oldBytes));
    }, timeout: t(40));
  });
}
