/// `clear()`, the sweep and `dispose` never wait on a removal the browser has
/// blocked.
///
/// Measured in Chrome (wrapper `chrome.sh`, raw lines; probe kept out of the
/// tree): a holder opened on the name; `deleteDatabase` requested twice while
/// it stayed open. `holder versionchange #1` once, +49 ms; `delete1 onblocked`
/// +50 ms; `delete2` fired no event at all in 10 s; after `holder.close()`,
/// `delete1 onsuccess` and `delete2 onsuccess`, no `onerror`. Firefox and Safari
/// are not measured here: see the report. A second `deleteDatabase` of a name whose first is
/// blocked fires nothing until its holder lets go (Chrome, measured: the second
/// request's `onblocked` never fires while the holder is open, and both
/// `onsuccess` fire after the holder closes; the IndexedDB specification, 5.3,
/// says the same). Each case here holds a second connection on a volume's
/// database and checks what the backend does around that.
library;

import 'dart:async';
import 'dart:js_interop';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/src/backends/indexed_db/indexed_db_backend_web.dart'
    show indexedDbBackendSettled;
import 'package:test/test.dart';
import 'package:web/web.dart' as web;

import '../../../tool/compat/web/idb_io.dart';
import '../../harness/timeouts.dart';
import 'indexed_db_helpers.dart';

var _databases = 0;

/// Opens the database [name] and keeps the connection, as an engine does.
Future<web.IDBDatabase> _holdOpen(String name) {
  final opened = Completer<web.IDBDatabase>();
  final request = web.window.indexedDB.open(name);
  request.onsuccess = ((web.Event _) {
    opened.complete(request.result as web.IDBDatabase);
  }).toJS;
  request.onerror = ((web.Event _) {
    opened.completeError(StateError('the hold of $name failed'));
  }).toJS;
  return opened.future;
}

Future<JSAny?> _tombstone(String name, String volume) =>
    rawGet(name, 'reserved', 'volumes/.tombstone/$volume'.toJS);

/// Registers the tests of a removal the browser has blocked.
void registerIndexedDbRowClearTombstoneTests() {
  group('IndexedDB removals the browser has blocked', () {
    test(
      'a tombstone the browser has not finished survives clear, a write, '
      'a sweep and a reopen; the database goes once the holder lets go',
      () async {
        final name = 'cellar_row_clear_tombstone_${_databases++}';
        final backend = IndexedDbBackend(databaseName: name);
        final volumes = backend.capabilities.volumes!;
        final made = await volumes.create('db/a') as VolumeIndexedDb;
        await backend.write('k', Uint8List.fromList([1]));
        final volumeName = made.databaseName;
        final holder = await _holdOpen(volumeName);

        await volumes.delete('db/a');
        await backend.capabilities.clearer!.clear();
        await backend.dispose();

        final reopened = IndexedDbBackend(databaseName: name);
        addTearDown(reopened.dispose);
        expect(
          await _tombstone(name, volumeName),
          isNotNull,
          reason: 'clear removed the tombstone of an unfinished deletion',
        );
        await reopened.write('w', Uint8List.fromList([2]));
        await reopened.capabilities.leftovers!.sweep();

        holder.close();
        await indexedDbBackendSettled(reopened);
        expect(await databaseExists(volumeName), isFalse);
      },
      timeout: t(5),
    );

    test('with no holder, clear leaves no database and no tombstone', () async {
      final name = 'cellar_row_clear_free_${_databases++}';
      final backend = IndexedDbBackend(databaseName: name);
      addTearDown(backend.dispose);
      final volumes = backend.capabilities.volumes!;
      final made = await volumes.create('db/a') as VolumeIndexedDb;
      await volumes.delete('db/a');

      await backend.capabilities.clearer!.clear();

      expect(await databaseExists(made.databaseName), isFalse);
      expect(await _tombstone(name, made.databaseName), isNull);
    }, timeout: t(5));

    test('of two volumes with one held, the free one is gone at the return and '
        'the held one keeps its tombstone', () async {
      final name = 'cellar_row_clear_two_${_databases++}';
      final backend = IndexedDbBackend(databaseName: name);
      addTearDown(backend.dispose);
      final volumes = backend.capabilities.volumes!;
      final held = await volumes.create('db/held') as VolumeIndexedDb;
      final free = await volumes.create('db/free') as VolumeIndexedDb;
      final holder = await _holdOpen(held.databaseName);
      addTearDown(() => holder.close());

      await volumes.delete('db/held');
      await volumes.delete('db/free');
      await backend.capabilities.clearer!.clear();

      expect(await databaseExists(free.databaseName), isFalse);
      expect(await _tombstone(name, held.databaseName), isNotNull);
    }, timeout: t(5));

    test('clear twice while the removal is held: both calls return', () async {
      final name = 'cellar_row_clear_twice_${_databases++}';
      final backend = IndexedDbBackend(databaseName: name);
      addTearDown(backend.dispose);
      final volumes = backend.capabilities.volumes!;
      final made = await volumes.create('db/a') as VolumeIndexedDb;
      final holder = await _holdOpen(made.databaseName);
      addTearDown(() => holder.close());
      await volumes.delete('db/a');

      await backend.capabilities.clearer!.clear();
      await backend.capabilities.clearer!.clear();

      expect(await _tombstone(name, made.databaseName), isNotNull);
    }, timeout: t(5));

    test('dispose returns with a removal blocked; a backend opened after the '
        'holder lets go removes the database', () async {
      final name = 'cellar_row_clear_dispose_${_databases++}';
      final backend = IndexedDbBackend(databaseName: name);
      final volumes = backend.capabilities.volumes!;
      final made = await volumes.create('db/a') as VolumeIndexedDb;
      final holder = await _holdOpen(made.databaseName);
      await volumes.delete('db/a');

      await backend.dispose();
      holder.close();

      expect(
        await _tombstone(name, made.databaseName),
        isNotNull,
        reason: 'the disposed backend cannot take its own tombstone off',
      );

      // A backend sweeps from its first operation on, never before it.
      final later = IndexedDbBackend(databaseName: name);
      addTearDown(later.dispose);
      await later.exists('k');
      await indexedDbBackendSettled(later);
      expect(await databaseExists(made.databaseName), isFalse);
      expect(await _tombstone(name, made.databaseName), isNull);
    }, timeout: t(5));
  });
}
