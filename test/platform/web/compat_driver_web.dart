// Builds an IndexedDB backend in a fresh database per seed, in a real browser.
library;

import 'package:cellar/backend.dart';

import '../../batteries/compat_driver_battery.dart';

var _databases = 0;

/// The compat driver over the IndexedDB backend. Each seed gets its own
/// database name; the browser keeps the databases for the run's life.
void registerCompatIndexedDbTests() {
  registerCompatDriverTests('IndexedDbBackend', (seed) async {
    final name = 'cellar_compat_${seed}_${_databases++}';
    return (
      backend: IndexedDbBackend(databaseName: name),
      cleanUp: () async {},
    );
  });
}
