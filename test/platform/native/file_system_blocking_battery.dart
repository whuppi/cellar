/// How long a call holds the isolate that makes it, over a real folder. The
/// scenarios are in test/batteries/blocking_battery.dart.
library;

import 'package:cellar/cellar.dart';
import 'package:test/test.dart';

import '../../batteries/blocking_battery.dart';
import '../../harness/temp_dir.dart';

/// Registers the scenarios over a folder of its own for each test.
void registerFileSystemBlockingTests() {
  runBlockingBattery('FileSystemBackend', () async {
    final folder = await makeTempDir('cellar_blocking_');
    addTearDown(() => deleteTempDir(folder));
    return ({CellarEncryption? encryption}) {
      final cellar = Cellar(
        name: 'blocking',
        roots: StorageRoots(persistent: folder.path, purgeable: folder.path),
        buckets: const {'default': blockingBucket},
        encryption: encryption,
      );
      addTearDown(cellar.dispose);
      return cellar;
    };
  });
}
