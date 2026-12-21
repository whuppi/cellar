// Builds an IndexedDB backend in a fresh database per seed, in a real browser.
// The seed set is read from the compile-time defines `CELLAR_COMPAT_SEEDS` and
// `CELLAR_COMPAT_ROTATING`. No runner passes them yet: this package:test has no
// define option, so the browser runs the default set (see the plan's open
// question about how a browser run gets a seed set).
library;

import 'package:cellar/backend.dart';

import '../../batteries/compat_driver_battery.dart';

var _databases = 0;

/// The seed set the browser runners hold, from the compile-time defines.
List<int> compatSeedsFromDefines() => compatSeedSet(
  spec: const String.fromEnvironment('CELLAR_COMPAT_SEEDS'),
  rotating: const String.fromEnvironment('CELLAR_COMPAT_ROTATING'),
);

/// The command that replays [seed] in the web suite.
String compatWebReplay(int seed) =>
    'dart test -p chrome --define CELLAR_COMPAT_SEEDS=$seed '
    'test/runners/web_runner_test.dart -n compat';

/// The compat driver over the IndexedDB backend. Each seed gets its own
/// database name; the browser keeps the databases for the run's life.
void registerCompatIndexedDbTests() {
  registerCompatDriverTests(
    label: 'IndexedDbBackend',
    seeds: compatSeedsFromDefines(),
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
