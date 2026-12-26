// Browser only: a sealed object as an IndexedDB row and as a part store record,
// and the store of sealed objects that tool/compat/sealed/ dumps.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';

import 'package:cellar/backend.dart';
import 'package:test/test.dart';
import 'package:web/web.dart' as web;

import '../../../tool/compat/core/idb_dump.dart';
import '../../../tool/compat/sealed/sealed_plan.dart';
import '../../../tool/compat/sealed/web_store.dart';
import '../../../tool/compat/web/idb_io.dart';
import '../../batteries/sealed_fixtures_shared.dart';
import '../../batteries/sealed_on_disk_shared.dart';
import '../../harness/timeouts.dart';

/// The `objects` row of a sealed object.
const String _row =
    '{"size":4145,"rev":"<rev 32>","contentType":"image/jpeg",'
    '"metadata":{"album":"x","cellar.enc.seal":"<seal>"},"writtenAt":<time>,'
    '"agedFrom":null,"generation":"<token 16>","lease":"<token 16>",'
    '"partCount":1,"crc32":null}';

@JS('JSON.stringify')
external JSString _stringify(JSAny? value);

/// The `objects` row at [key] of the database [name], as the browser itself
/// writes it: a number has one text there, which Dart compiled to WebAssembly
/// would read as a double.
Future<String> _rowOf(String name, String key) async {
  final opened = Completer<web.IDBDatabase>();
  final request = web.window.indexedDB.open(name);
  request.onsuccess = ((web.Event _) {
    opened.complete(request.result! as web.IDBDatabase);
  }).toJS;
  request.onerror = ((web.Event _) {
    opened.completeError(StateError('open $name failed'));
  }).toJS;
  final database = await opened.future;
  try {
    final row = Completer<String>();
    final get = database
        .transaction('objects'.toJS, 'readonly')
        .objectStore('objects')
        .get(key.toJS);
    get.onsuccess = ((web.Event _) {
      row.complete(_stringify(get.result).toDart);
    }).toJS;
    get.onerror = ((web.Event _) {
      row.completeError(StateError('get $key failed'));
    }).toJS;
    return await row.future;
  } finally {
    database.close();
  }
}

void registerSealedFormatWebTests() {
  var counter = 0;
  runSealEntryPins();
  runSealedOnDiskBattery(
    'a part store record',
    openSealedParts,
    pinned: sealedPartRecord,
  );
  runSealedOnDiskBattery('an IndexedDB row', () async {
    final name = 'cellar_sealed_row_${counter++}';
    final store = IndexedDbBackend(databaseName: name);
    return (
      store: store,
      record: (String key) => _rowOf(name, key),
      close: () async {
        await store.dispose();
        await deleteDatabases([name]);
      },
    );
  }, pinned: _row);

  runSealedFixtureBattery(
    '$sealedWebStack, as the generator dumps it',
    () async => openSealedWebDump(await sealedWebDump()),
    close: () => deleteDatabases([sealedWebDatabase]),
  );

  for (final tag in sealedFixtureTags) {
    runSealedFixtureBattery('$sealedWebStack of $tag', () async {
      final channel = spawnHybridUri('../platform/web/idb_dump_hybrid.dart');
      channel.sink.add({
        'op': 'load',
        'path': '${sealedFixturePath(tag, sealedWebStack)}.idb.json.gz',
      });
      final reply = (await channel.stream.first)! as Map<Object?, Object?>;
      return openSealedWebDump(base64.decode(reply['bytes']! as String));
    }, close: () => deleteDatabases([sealedWebDatabase]));
  }

  test('the dump of the sealed store has one database, and its objects are '
      'those of the plan', () async {
    final dump = await sealedWebDump();
    await checkSealedWebDump(dump);
    final database = decodeIdbDump(utf8.decode(dump)).single;
    expect(database.name, sealedWebDatabase);
    final objects = database.stores.singleWhere(
      (store) => store.name == 'objects',
    );
    expect([
      for (final row in objects.rows) row.key,
    ], containsAll([for (final object in sealedPlan) object.key]));
    expect(dump.length, lessThan(256 * 1024));
  }, timeout: t(30));
}
