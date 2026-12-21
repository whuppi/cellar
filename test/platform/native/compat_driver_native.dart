// vm-only: builds a file-system backend in a fresh temp folder per seed, and
// reads the seed set from the environment.
library;

import 'dart:io';

import 'package:cellar/backend.dart';

import '../../batteries/compat_driver_battery.dart';

/// The seed set the VM runners hold: `CELLAR_COMPAT_SEEDS` and
/// `CELLAR_COMPAT_ROTATING`, read from the environment.
List<int> compatSeedsFromEnvironment() => compatSeedSet(
  spec: Platform.environment['CELLAR_COMPAT_SEEDS'] ?? '',
  rotating: Platform.environment['CELLAR_COMPAT_ROTATING'] ?? '',
);

/// The command that replays [seed] on the file-system runner.
String compatFileSystemReplay(int seed) =>
    'CELLAR_COMPAT_SEEDS=$seed dart test '
    'test/runners/native_file_system_runner_test.dart -n compat';

/// The compat driver over the file-system backend. Each seed gets its own
/// temp folder, removed when the seed ends.
void registerCompatFileSystemTests() {
  registerCompatDriverTests(
    label: 'FileSystemBackend',
    selection: () async => compatSeedsFromEnvironment(),
    replay: compatFileSystemReplay,
    make: (seed) async {
      final folder = await Directory.systemTemp.createTemp(
        'cellar_compat_$seed',
      );
      return (
        backend: FileSystemBackend(folder.path),
        cleanUp: () async {
          await folder.delete(recursive: true);
        },
      );
    },
  );
}
