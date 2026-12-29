/// How long a call holds the isolate that makes it, and what other code may do
/// while it pauses, over a real folder. The scenarios are in
/// test/batteries/blocking_battery.dart and pause_battery.dart.
library;

import 'package:cellar/cellar.dart';
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:test/test.dart';

import '../../batteries/asks_battery.dart';
import '../../batteries/blocking_battery.dart';
import '../../batteries/chunk_drain_blocking_battery.dart';
import '../../batteries/pause_battery.dart';
import '../../harness/temp_dir.dart';

/// Registers the scenarios over a folder of its own for each test.
void registerFileSystemBlockingTests() {
  runBlockingBattery('FileSystemBackend', _folderStore);
  runPauseBattery('FileSystemBackend', _folderStore);
  runAsksBattery(
    'FileSystemBackend',
    _folderStore,
    // The 64 slices of 256 KiB, each a copy and a sum of four pieces: 64 x 3.
    write: (0, 192),
    // The sum of what was read: between 256 pieces of 64 KiB.
    read: (0, 255),
    // The sweep over two names for each object, by 256.
    open: (4, 64),
    // Two names for each object, 16,384 in 16 runs: met by 256, 64; four merges
    // by 256, 4 x 64; walked by 256, 64. Then the sort of the answer, 8 runs and
    // three merges, 8 + 3 x 32. Of 512 objects: 4 + 4, and one run.
    list: (9, 488),
  );
  runLargeChunkDrainBattery('FileSystemBackend', () async {
    final folder = await makeTempDir('cellar_drain_');
    final store = FileSystemBackend(folder.path);
    addTearDown(() async {
      await store.dispose();
      await deleteTempDir(folder);
    });
    return store;
  });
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
