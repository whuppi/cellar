/// Sealed objects, over a real folder.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:cellar/backend.dart' hide FileSystemBackend;
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:test/test.dart';

import '../../batteries/cellar_names_stamp_battery.dart';
import '../../batteries/move_rewriting_battery.dart';
import '../../batteries/sealed_layer_battery.dart';
import '../../batteries/sealed_objects_battery.dart';
import '../../batteries/sealed_transfers_battery.dart';
import '../../batteries/stream_error_place_battery.dart';
import '../../harness/temp_dir.dart';
import '../../harness/test_encryption.dart';
import '../../harness/volatile_file_system.dart';

/// Keeps the most bytes one ranged read asked for.
final class _Asked extends ForwardingBackend {
  _Asked(super.inner);

  int most = 0;

  @override
  Future<Uint8List> readRange(
    String key, {
    required int start,
    required int length,
  }) {
    if (length > most) most = length;
    return super.readRange(key, start: start, length: length);
  }
}

void registerFileSystemSealedObjectsTests() {
  group('on the filesystem', () {
    late Directory tempRoot;
    var counter = 0;
    setUpAll(() async => tempRoot = await makeTempDir('sealed_fs_'));
    tearDownAll(() => deleteTempDir(tempRoot));

    SealedStore create() {
      final files = FileSystemBackend('${tempRoot.path}/${counter++}');
      return (store: files, close: files.dispose);
    }

    test('a range over a sparse body asks the file for 16 MiB at a '
        'time', () async {
      final folder = '${tempRoot.path}/${counter++}';
      final files = _Asked(FileSystemBackend(folder));
      addTearDown(files.inner.dispose);
      final layer = encryptedOver(files);
      await layer.write('a', Uint8List(10000));
      const claimed = 256 << 20;
      final body = await File('$folder/a').open(mode: FileMode.append);
      await body.truncate(claimed);
      await body.close();

      final size = (await layer.head('a'))!.size;
      expect(size, greaterThan(claimed - (claimed >> 7)));
      files.most = 0;
      await expectLater(
        layer.readRange('a', start: 1, length: size - 1),
        throwsA(isA<ChunkVerificationError>()),
      );
      expect(files.most, inInclusiveRange(1, 16 << 20));
    });

    runStreamErrorPlaceBattery('FileSystemBackend', () {
      final disk = VolatileFileSystem();
      return (
        store: fileSystemBackendWithSeams('/store', os: disk),
        holds: () async => [
          await for (final entry in disk.listFolder('/store', recursive: true))
            if (entry.isFile &&
                !RegExp(r'/\.cellar/(clock|format|locks/|owners/)|cellar-state')
                    .hasMatch(entry.path))
              entry.path,
        ],
      );
    });
    runSealedObjectsBattery('FileSystemBackend over a folder', create);
    runSealedLayerBattery('FileSystemBackend over a folder', create);
    runSealedTransfersBattery('FileSystemBackend over a folder', create);
    runMoveRewritingBattery('FileSystemBackend', () => create().store);
    runCellarNamesStampBattery('FileSystemBackend', () => create().store);
  });
}
