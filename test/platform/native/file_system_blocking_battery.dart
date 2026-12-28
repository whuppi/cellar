/// How long a call holds the isolate that makes it, and what other code may do
/// while it pauses, over a real folder. The scenarios are in
/// test/batteries/blocking_battery.dart and pause_battery.dart.
library;

import 'package:cellar/cellar.dart';
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:test/test.dart';

import '../../batteries/blocking_battery.dart';
import '../../batteries/chunk_drain_blocking_battery.dart';
import '../../batteries/pause_battery.dart';
import '../../harness/temp_dir.dart';

/// Registers the scenarios over a folder of its own for each test.
void registerFileSystemBlockingTests() {
  runBlockingBattery('FileSystemBackend', _folderStore);
  runPauseBattery('FileSystemBackend', _folderStore);
  runChunkDrainBlockingBattery('FileSystemBackend', () async {
    final folder = await makeTempDir('cellar_drain_');
    final store = FileSystemBackend(folder.path);
    addTearDown(() async {
      await store.dispose();
      await deleteTempDir(folder);
    });
    return store;
    // A short run: a long one beside the other suites meets their gaps too.
  }, stores: (8, 32));
}

Future<BlockingStore> _folderStore() async {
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
}
