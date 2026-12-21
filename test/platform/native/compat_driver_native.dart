// vm-only: builds a file-system backend in a fresh temp folder per seed.
library;

import 'dart:io';

import 'package:cellar/backend.dart';

import '../../batteries/compat_driver_battery.dart';

/// The compat driver over the file-system backend. Each seed gets its own
/// temp folder, removed when the seed ends.
void registerCompatFileSystemTests() {
  registerCompatDriverTests('FileSystemBackend', (seed) async {
    final folder = await Directory.systemTemp.createTemp('cellar_compat_$seed');
    return (
      backend: FileSystemBackend(folder.path),
      cleanUp: () async {
        await folder.delete(recursive: true);
      },
    );
  });
}
