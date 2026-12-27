/// The two-instance battery of the chunk layer over `IndexedDbBackend`: one
/// database, opened as the old store and as the current store by each of the
/// two instances. Browser only.
library;

import 'package:cellar/backend.dart';

import '../../batteries/chunk_drain_race_battery.dart' show GatedStore;
import '../../batteries/chunk_two_instance_battery.dart';
import '../../harness/test_scoped_store.dart';
import 'indexed_db_helpers.dart';

var _databases = 0;

/// The stores of two instances over one fresh database.
Future<TwoStores> _databaseStores() async {
  final name = 'cellar_chunk_two_${_databases++}';
  await ensureStoreSchema(name);
  final firstOld = endsWithTest(IndexedDbBackend(databaseName: name));
  final firstCurrent = GatedStore(
    endsWithTest(IndexedDbBackend(databaseName: name)),
  );
  final secondOld = endsWithTest(IndexedDbBackend(databaseName: name));
  final secondCurrent = GatedStore(
    endsWithTest(IndexedDbBackend(databaseName: name)),
  );
  return (
    oldFirst: firstOld,
    currentFirst: firstCurrent,
    oldSecond: secondOld,
    currentSecond: secondCurrent,
    gates: [firstCurrent, secondCurrent],
    close: () async {
      await firstOld.dispose();
      await secondOld.dispose();
    },
  );
}

/// Registers the two-instance battery over IndexedDB.
void registerChunkIndexedDbTwoInstanceTests() {
  runChunkTwoInstanceBattery('IndexedDbBackend, one database', _databaseStores);
}
