import 'dart:typed_data';

import 'package:cellar/cellar_lowlevel.dart';
import 'package:cellar/src/core/reserved_metadata.dart';

/// Writes into [records] the records [ChunkedBackend] keeps for the object
/// [key] holding [bytes]: one chunk and the manifest that names it.
///
/// [records] is the store under the chunk layer, written to directly, so the
/// key rule of the layer does not run. It is how a test holds objects that an
/// older version stored, such as `a` beside `a/x`.
Future<void> plantChunkedObject(
  StorageBackend records,
  String key,
  Uint8List bytes,
) async {
  await records.write(
    '$key${ChunkedBackend.generationPrefix}0${ChunkedBackend.chunkPrefix}0',
    bytes,
  );
  await records.write(
    '$key${ChunkedBackend.manifestSuffix}',
    Uint8List(0),
    WriteOptions(
      metadata: {
        metaGeneration: '0',
        metaChunkCount: '1',
        metaTotalSize: '${bytes.length}',
      },
    ),
  );
}
