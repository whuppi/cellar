/// M16: a copy does not tear when its source is rewritten while it runs. The
/// copy pins the source's version before it reads that version's parts, so the
/// destination is the pinned version whole, and the source keeps its new one.
/// A verify takes the checksum and the bytes from one version in the same way.
library;

import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/src/backends/indexed_db/store/object_reads.dart'
    show debugBeforeVerifyPin;
import 'package:cellar/src/backends/indexed_db/store/object_transfers.dart'
    show debugBeforeCopyBody;
import 'package:test/test.dart';

import '../../harness/timeouts.dart';

var _databases = 0;

/// Registers the tests of a copy and a verify whose object is rewritten while
/// they run.
void registerIndexedDbRowCopyTests() {
  group('IndexedDB copy under a rewrite of its source', () {
    test('the destination is the version the copy pinned, whole, while the '
        'source keeps the rewrite', () async {
      final name = 'cellar_row_copy_tear_${_databases++}';
      final backend = IndexedDbBackend(databaseName: name);
      addTearDown(backend.dispose);
      final oldBytes = Uint8List(5 * 1024 * 1024)
        ..fillRange(0, 5 * 1024 * 1024, 1);
      final newBytes = Uint8List(5 * 1024 * 1024)
        ..fillRange(0, 5 * 1024 * 1024, 2);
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

  group('IndexedDB verify beside a rewrite of its object', () {
    for (final (what, checksum, outcome) in [
      ('one that keeps a checksum', true, VerifyOutcome.verified),
      ('one that keeps none', false, VerifyOutcome.noChecksum),
    ]) {
      test('a rewrite that lands after the lookup, $what, is what verify '
          'answers for', () async {
        final name = 'cellar_row_verify_${_databases++}';
        final backend = IndexedDbBackend(databaseName: name, checksum: true);
        addTearDown(backend.dispose);
        final writer = IndexedDbBackend(databaseName: name, checksum: checksum);
        addTearDown(writer.dispose);
        await backend.write('k', Uint8List.fromList([1, 2, 3]));

        var landed = false;
        debugBeforeVerifyPin = () async {
          debugBeforeVerifyPin = null;
          await writer.write('k', Uint8List.fromList([4, 5, 6, 7]));
          landed = true;
        };
        addTearDown(() => debugBeforeVerifyPin = null);

        expect(await backend.capabilities.verifier!.verify('k'), outcome);
        expect(landed, isTrue);
        expect(await backend.read('k'), [4, 5, 6, 7]);
      });
    }
  });
}
