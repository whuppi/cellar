/// The browser's store of sealed objects: made by today's code, dumped, and
/// read again from the dump. Browser only.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:cellar/backend.dart';

import '../core/idb_dump.dart';
import '../web/idb_io.dart';
import 'sealed_plan.dart';

/// The database every dump holds.
const String sealedWebDatabase = 'cellar_sealed_objects';

/// The dump of a new store that holds the plan.
Future<Uint8List> sealedWebDump() async {
  await deleteDatabases([sealedWebDatabase]);
  final store = IndexedDbBackend(databaseName: sealedWebDatabase);
  try {
    await writeSealedPlan(store);
  } finally {
    await store.dispose();
  }
  final dump = await dumpDatabases([sealedWebDatabase]);
  await deleteDatabases([sealedWebDatabase]);
  return dump;
}

/// Loads [dump] into the browser and answers a backend over it.
Future<StorageBackend> openSealedWebDump(Uint8List dump) async {
  final names = [
    for (final database in decodeIdbDump(utf8.decode(dump))) database.name,
  ];
  await loadDatabases(dump);
  return IndexedDbBackend(databaseName: names.single);
}

/// Throws unless [dump] holds the plan.
Future<void> checkSealedWebDump(Uint8List dump) async {
  final store = await openSealedWebDump(dump);
  try {
    final layer = sealedPlanLayer(store);
    for (final object in sealedPlan) {
      final bytes = await layer.read(object.key);
      if (base64.encode(bytes) != base64.encode(object.plaintext)) {
        throw StateError('$sealedWebStack: ${object.key} reads otherwise');
      }
    }
  } finally {
    await store.dispose();
    await deleteDatabases([sealedWebDatabase]);
  }
}
