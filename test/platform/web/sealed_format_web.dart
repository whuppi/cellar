// Browser only: a sealed object as an IndexedDB row and as a part store record,
// and the store of sealed objects that tool/compat/sealed/ dumps.
library;

import 'dart:convert';

import 'package:cellar/backend.dart';
import 'package:test/test.dart';

import '../../../tool/compat/core/idb_dump.dart';
import '../../../tool/compat/sealed/sealed_plan.dart';
import '../../../tool/compat/sealed/web_store.dart';
import '../../../tool/compat/web/idb_io.dart';
import '../../batteries/sealed_fixtures_battery.dart';
import '../../batteries/sealed_on_disk_battery.dart';
import '../../harness/timeouts.dart';

/// The `objects` row of a sealed object.
const String _row =
    '{"size":4145,"rev":"<rev 32>","contentType":"image/jpeg",'
    '"metadata":{"album":"x","cellar.enc.seal":"<seal>"},"writtenAt":<time>,'
    '"agedFrom":null,"generation":"<token 16>","lease":"<token 16>",'
    '"partCount":1,"crc32":null}';

/// The `objects` row at [key] of the database [name], as its text.
Future<String> _rowOf(String name, String key) async {
  final dump = utf8.decode(await dumpDatabases([name]));
  final objects = decodeIdbDump(dump).single.stores
      .singleWhere((store) => store.name == 'objects');
  return jsonEncode(objects.rows.singleWhere((row) => row.key == key).value);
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
