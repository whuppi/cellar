/// The IndexedDB database versions: the schema each opens at, the stores each
/// schema holds, and the steps that create them.
library;

import 'package:meta/meta.dart';
import 'package:web/web.dart' as web;

import 'package:cellar/src/backends/indexed_db/format/indexed_db_ladder.dart'
    show indexedDbFrom1FilesStore;
import 'package:cellar/src/backends/indexed_db/indexed_db_door.dart';
import 'package:cellar/src/backends/indexed_db/layout/indexed_db_names.dart';

/// The schema this code writes. Its database opens at [databaseVersionOf].
const int indexedDbSchemaVersion = 2;

/// The database version of [schema]: `schema * 1000`. The versions above it
/// are the repairs of that schema, one per open that found a store missing.
int databaseVersionOf(int schema) => schema * 1000;

/// The schema [version] belongs to. The first release's database opened at
/// version 1, and an unreleased build's at version 2; both belong to schema 1.
int schemaOf(int version) => version < 1000 ? 1 : version ~/ 1000;

/// Whether [version] is the last repair its schema can have: a repair above it
/// would belong to the next schema, so a store still missing there is refused.
bool isLastRepairOf(int version) => version % 1000 == 999;

/// The version a repair of the database at [version] opens at.
int nextRepairOf(int version) => version + 1;

/// The stores each schema holds, one list per schema. A database holds every
/// store of its schema, a fresh database gets all of them, and a repair creates
/// the ones the database lacks.
const Map<int, List<String>> indexedDbSchemaStores = {
  1: [indexedDbFrom1FilesStore],
  2: [
    indexedDbFrom1FilesStore,
    indexedDbObjectsStore,
    indexedDbPartsStore,
    indexedDbReservedStore,
  ],
};

/// The schemas in order, as [indexedDbSchemaStores] lists them.
const List<int> indexedDbSchemaRungVersions = [1, 2];

/// The names of the schema steps that created stores in this page, in order.
/// A test build reads it to prove the steps ran whole.
@visibleForTesting
final List<String> indexedDbSchemaRungLog = [];

/// The stores the current schema holds.
List<String> indexedDbStoresOfCurrentSchema() =>
    indexedDbSchemaStores[indexedDbSchemaVersion]!;

/// Creates each store of every schema that [db] lacks. Only stores are
/// created and no row is written, so a fresh database and a repair take the
/// same path.
void upgradeIndexedDbSchema(web.IDBDatabase db) {
  for (final schema in indexedDbSchemaRungVersions) {
    var created = false;
    for (final store in indexedDbSchemaStores[schema]!) {
      if (db.objectStoreNames.contains(store)) continue;
      checkIndexedDbStore(db.name, store, call: 'createObjectStore');
      db.createObjectStore(store);
      created = true;
    }
    if (created) indexedDbSchemaRungLog.add('to:$schema');
  }
}
