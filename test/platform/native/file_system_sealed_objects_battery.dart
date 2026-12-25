/// Sealed objects, over a real folder.
library;

import 'dart:io';

import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:test/test.dart';

import '../../batteries/cellar_names_stamp_battery.dart';
import '../../batteries/move_rewriting_battery.dart';
import '../../batteries/sealed_layer_battery.dart';
import '../../batteries/sealed_objects_battery.dart';
import '../../batteries/sealed_transfers_battery.dart';
import '../../harness/temp_dir.dart';

void registerFileSystemSealedObjectsTests() {
  group('on the filesystem', () {
    late Directory tempRoot;
    var counter = 0;
    setUpAll(() async => tempRoot = await makeTempDir('sealed_fs_'));
    tearDownAll(() async {
      try {
        await tempRoot.delete(recursive: true);
      } on FileSystemException {
        // A failed delete is ignored: the folder is left in the temp area.
      }
    });

    SealedStore create() {
      final files = FileSystemBackend('${tempRoot.path}/${counter++}');
      return (store: files, close: files.dispose);
    }

    runSealedObjectsBattery('FileSystemBackend over a folder', create);
    runSealedLayerBattery('FileSystemBackend over a folder', create);
    runSealedTransfersBattery('FileSystemBackend over a folder', create);
    runMoveRewritingBattery('FileSystemBackend', () => create().store);
    runCellarNamesStampBattery('FileSystemBackend', () => create().store);
  });
}
