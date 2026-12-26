import 'dart:typed_data';

import 'package:cellar/src/backends/indexed_db/format/indexed_db_sizes.dart'
    show bodyPartSize;
import 'package:cellar/src/backends/indexed_db/format/old_objects_engine.dart';

/// The reads of an old object that are one call.
extension OldObjectReads on OldObjectsEngine {
  /// Every byte of the object held at [key].
  Future<Uint8List> readWhole(String key) async {
    final read = await openRead(key);
    try {
      final builder = BytesBuilder(copy: false);
      while (true) {
        final part = await read.part(builder.length, bodyPartSize);
        if (part.isEmpty) return builder.takeBytes();
        builder.add(part);
      }
    } finally {
      await read.close();
    }
  }

  /// The bytes `[start, start+length)` of the object held at [key].
  Future<Uint8List> readRange(
    String key, {
    required int start,
    required int length,
  }) async {
    final read = await openRead(key, from: start);
    try {
      return await read.part(start, length);
    } finally {
      await read.close();
    }
  }
}
