/// How long a call holds the isolate that makes it, and what other code may do
/// while it pauses, over a real folder. The scenarios are in
/// test/batteries/blocking_battery.dart and pause_battery.dart.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:cellar/cellar.dart';
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/platform/linux/linux_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/platform/windows/windows_file_system_os.dart';
import 'package:cellar/src/foundation/event_loop/event_loop.dart';
import 'package:test/test.dart';

import '../../batteries/asks_battery.dart';
import '../../batteries/blocking_battery.dart';
import '../../batteries/chunk_drain_blocking_battery.dart';
import '../../batteries/pause_battery.dart';
import '../../batteries/stream_ownership_battery.dart';
import '../../harness/host_win32_calls.dart';
import '../../harness/temp_dir.dart';
import '../../harness/timeouts.dart';

/// Registers the scenarios over a folder of its own for each test.
void registerFileSystemBlockingTests() {
  // A whole file is read in slices of 1 MiB into one list. The system hands over a
  // file of one slice as its own list, with no copy, so the smaller body has two.
  runBlockingBattery(
    'FileSystemBackend',
    _folderStore,
    readSlice: 2 * 1024 * 1024,
  );
  runPauseBattery('FileSystemBackend', _folderStore);
  runStreamOwnershipBattery('FileSystemBackend', _folderStore);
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
  test(
    'a page of a folder of 100,000 names, printed',
    () async {
      final folder = await makeTempDir('cellar_many_names_');
      addTearDown(() => deleteTempDir(folder));
      await holdObjectsLaw(
        'FileSystemBackend, listPage of a folder of',
        (count) async {
          final root = Directory('${folder.path}/$count')..createSync();
          final backend = fileSystemBackendWithSeams(
            root.path,
            os: _ManyNamesOs(count),
          );
          addTearDown(backend.dispose);
          await backend.write('many/a', Uint8List(1));
          return () => backend.listPage('many/', limit: 4);
          // The names of the folder live until the page is made, so the longest block
          // is the collector's, which copies them.
        },
        stores: (1000, 100000),
        judged: false,
      );
    },
    tags: blockingTag,
    timeout: t(60),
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

/// The port of this system, but for the folder `many`: that one lists so many files
/// that no disk holds, in no order, a batch at a time as the system answers them.
abstract interface class _ManyNamesOs implements FileSystemOs {
  factory _ManyNamesOs(int count) => Platform.isWindows
      ? _WindowsManyNamesOs(count)
      : _PosixManyNamesOs(count);
}

mixin _ListsMany on FileSystemOs {
  int get count;

  @override
  Stream<FolderEntry> listFolder(String path, {required bool recursive}) {
    final folder = path.replaceAll(r'\', '/');
    if (!folder.endsWith('/many') && !folder.endsWith('/many/')) {
      return super.listFolder(path, recursive: recursive);
    }
    return _files(folder.endsWith('/') ? folder : '$folder/');
  }

  Stream<FolderEntry> _files(String folder) async* {
    for (var i = 0; i < count; i++) {
      // 7,919 is a prime that divides no count here, so each name comes once.
      final name = 'n${'${i * 7919 % count}'.padLeft(6, '0')}';
      yield FolderEntry(path: '$folder$name', isFile: true);
      if (i % 64 == 63) await eventLoopTurn();
    }
  }
}

final class _PosixManyNamesOs extends LinuxFileSystemOs
    with _ListsMany
    implements _ManyNamesOs {
  _PosixManyNamesOs(this.count);

  @override
  final int count;
}

final class _WindowsManyNamesOs extends WindowsFileSystemOs
    with _ListsMany
    implements _ManyNamesOs {
  _WindowsManyNamesOs(this.count) : super(calls: hostWin32Calls());

  @override
  final int count;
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
