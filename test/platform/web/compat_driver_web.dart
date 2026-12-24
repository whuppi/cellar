// Builds an IndexedDB backend in a fresh database per seed, in a real browser.
// The seed set comes from the VM through a hybrid channel (compat_seeds_hybrid.dart),
// so the browser reads the same settings as the VM runners.
library;

import 'package:cellar/backend.dart';
import 'package:test/test.dart';

import '../../batteries/compat_driver_battery.dart';

var _databases = 0;

/// The seed set the browser suites hold: the VM's `CELLAR_COMPAT_SEEDS` and
/// `CELLAR_COMPAT_ROTATING`, read by a hybrid file and parsed by
/// [compatSeedSet], the same function the VM uses. A browser that cannot
/// spawn the hybrid file fails here, and the message names that capability.
Future<List<int>> compatSeedsFromHybrid() async {
  final Object? channel;
  try {
    channel = spawnHybridUri('../platform/web/compat_seeds_hybrid.dart');
  } catch (error) {
    throw StateError(
      'the browser suite cannot spawn its seed hybrid (spawnHybridUri is '
      'unavailable to this run): $error',
    );
  }
  final settings = await (channel as dynamic).stream.first as Map;
  return compatSeedSet(
    spec: settings['spec'] as String,
    rotating: settings['rotating'] as String,
  );
}

/// The command that replays [seed] in the web suite.
String compatWebReplay(int seed) =>
    'CELLAR_COMPAT_SEEDS=$seed dart test -p chrome '
    'test/runners/web_runner_test.dart -n compat';

/// The compat driver over the IndexedDB backend. Each seed gets its own
/// database name; the browser keeps the databases for the run's life.
void registerCompatIndexedDbTests() {
  registerCompatDriverTests(
    label: 'IndexedDbBackend',
    selection: compatSeedsFromHybrid,
    replay: compatWebReplay,
    make: (seed) async {
      final name = 'cellar_compat_${seed}_${_databases++}';
      return (
        backend: IndexedDbBackend(databaseName: name),
        cleanUp: () async {},
      );
    },
  );
}
