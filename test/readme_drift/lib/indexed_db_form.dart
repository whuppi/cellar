import 'package:cellar/cellar.dart';
import 'package:drift/drift.dart';
import 'package:drift/wasm.dart';

/// The drift database of an IndexedDB volume. drift's managed workers open the
/// database this volume registered, by the name the volume gives: the call
/// takes that name, never `WasmDatabase.open`, which picks its own place.
Future<DatabaseConnection> openIndexedDbDatabase(VolumeIndexedDb volume) async {
  final probed = await WasmDatabase.probe(
    sqlite3Uri: Uri.parse('sqlite3.wasm'),
    driftWorkerUri: Uri.parse('drift_worker.dart.js'),
    databaseName: volume.databaseName,
  );
  // Enum values are ordered by preference: sharedIndexedDb before
  // unsafeIndexedDb.
  final storages = [
    for (final storage in probed.availableStorages)
      if (storage.storageApi == WebStorageApi.indexedDb) storage,
  ]..sort((a, b) => a.index.compareTo(b.index));
  if (storages.isEmpty) {
    throw StateError('This browser cannot keep the database.');
  }
  return probed.open(storages.first, volume.databaseName);
}
