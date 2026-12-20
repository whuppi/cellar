/// The IndexedDB database-version steps: every rung creates stores only and
/// writes no row.
library;

import 'package:meta/meta.dart';
import 'package:web/web.dart' as web;

import 'package:cellar/src/backends/indexed_db/format/indexed_db_ladder.dart'
    show indexedDbFrom1FilesStore;
import 'package:cellar/src/backends/indexed_db/layout/indexed_db_names.dart';

/// The database version this code opens.
const int indexedDbSchemaVersion = 2;

/// The version each schema rung brings the store to, in order.
const List<int> indexedDbSchemaRungVersions = [1, 2];

/// The names of the schema rungs that ran in this page, in order. A test
/// build reads it to prove the ladder ran whole.
@visibleForTesting
final List<String> indexedDbSchemaRungLog = [];

/// Runs the schema rungs a store below [oldVersion] has not run yet. Every
/// rung creates stores only and writes no row, so it cannot fail for lack of
/// room.
void upgradeIndexedDbSchema(web.IDBDatabase db, int oldVersion) {
  if (oldVersion < 1) {
    db.createObjectStore(indexedDbFrom1FilesStore);
    indexedDbSchemaRungLog.add('to:1');
  }
  if (oldVersion < 2) {
    db.createObjectStore(indexedDbObjectsStore);
    db.createObjectStore(indexedDbPartsStore);
    db.createObjectStore(indexedDbReservedStore);
    indexedDbSchemaRungLog.add('to:2');
  }
}
