import 'dart:typed_data';

import 'package:cellar/src/backends/indexed_db/format/indexed_db_sizes.dart'
    show bodyPartSize;
import 'package:cellar/src/backends/indexed_db/format/old_objects_engine.dart';
import 'package:cellar/src/foundation/bytes_in_turns.dart';

/// The reads of an old object that are one call.
extension OldObjectReads on OldObjectsEngine {
  /// Every byte of the object held at [key].
  Future<Uint8List> readWhole(String key) async {
    final read = await openRead(key);
    try {
      final parts = <Uint8List>[];
      var length = 0;
      while (true) {
        final part = await read.part(length, bodyPartSize);
        if (part.isEmpty) return await joinInTurns(parts);
        parts.add(part);
        length += part.length;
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
