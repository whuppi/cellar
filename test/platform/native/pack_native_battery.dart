// vm-only: a store the file-system backend wrote, packed and unpacked, must hold
// the same bytes, times and etags, and open with the same dump.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart';
import 'package:test/test.dart';

import '../../../tool/compat/api_2/adapter.dart';
import '../../../tool/compat/core/dump.dart';
import '../../../tool/compat/core/ops.dart';
import '../../../tool/compat/core/run.dart';
import '../../../tool/compat/native/pack_io.dart';
import '../../harness/timeouts.dart';

/// Every file and folder under [folder], with its bytes (null for a folder)
/// and its modification time in microseconds.
Future<Map<String, (Uint8List?, int)>> _tree(String folder) async {
  final root = Directory(folder);
  final tree = <String, (Uint8List?, int)>{};
  await for (final entity in root.list(recursive: true, followLinks: false)) {
    final relative = entity.path.substring(root.path.length + 1);
    final micros = entity.statSync().modified.microsecondsSinceEpoch;
    tree[relative] = (
      entity is File ? await entity.readAsBytes() : null,
      micros,
    );
  }
  return tree;
}

/// The etag of every key the store lists, by key.
Future<Map<String, String?>> _etags(Cellar cellar) async {
  final etags = <String, String?>{};
  for (final key in await cellar.listKeys('')) {
    etags[key] = (await cellar.head(key))!.etag;
  }
  return etags;
}

void registerPackNativeTests() {
  test('a file-system store packs into one file that unpacks with its bytes, '
      'names, times and etags, and packs the same twice', () async {
    final source = await Directory.systemTemp.createTemp('cellar_pack_src_');
    final target = await Directory.systemTemp.createTemp('cellar_pack_dst_');
    final unpacked = '${target.path}/store';
    try {
      // The step-11 driver writes the store: seed 1, 200 ops.
      final first = FileSystemBackend(source.path);
      final writer = Cellar.withBackends({
        'default': first,
      }, defaultBucket: 'default');
      await writer.open();
      final writerStore = CellarCompatStore(writer);
      await runOps(writerStore, generateOps(1, 200));
      final dump = await StoreDump.of(writerStore);
      final etags = await _etags(writer);
      await writer.dispose();
      await first.dispose();

      // (0) packing twice gives the same bytes, and the gzip header time is 0.
      final packed = await packFolder(source.path);
      expect(await packFolder(source.path), packed);
      expect(packed.sublist(4, 8), [0, 0, 0, 0]);

      // Unpack into a fresh folder, with the times.
      await unpackInto(packed, unpacked);

      // (a) every folder and file is there, and every file's bytes and
      // modification time equal the original's. A folder's time is not
      // restored (see unpackInto).
      final original = await _tree(source.path);
      final copy = await _tree(unpacked);
      expect(copy.keys.toSet(), original.keys.toSet());
      for (final entry in original.entries) {
        final (bytes, micros) = copy[entry.key]!;
        expect(bytes, entry.value.$1, reason: '${entry.key} bytes');
        if (entry.value.$1 != null) {
          expect(micros, entry.value.$2, reason: '${entry.key} time');
        }
      }

      // (b) today's code opens the unpacked store and its dump is the same.
      final second = FileSystemBackend(unpacked);
      final reader = Cellar.withBackends({
        'default': second,
      }, defaultBucket: 'default');
      await reader.open();
      expect(
        await StoreDump.of(CellarCompatStore(reader)),
        dump,
        reason: 'the unpacked store opens with a different dump',
      );

      // (c) the etags are unchanged, and a write through the unpacked store
      // makes no object read as replaced from outside.
      expect(await _etags(reader), etags);
      await reader.write('after/unpack', Uint8List.fromList([9, 9]));
      final afterWrite = await _etags(reader);
      for (final key in etags.keys) {
        expect(afterWrite[key], etags[key], reason: '$key changed its etag');
      }
      await reader.dispose();
      await second.dispose();
    } finally {
      await source.delete(recursive: true);
      await target.delete(recursive: true);
    }
  }, timeout: t(60));
}
