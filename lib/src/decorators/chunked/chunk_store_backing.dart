import 'dart:typed_data';

import 'package:cellar/src/core/write_options.dart';

/// What the chunked layer asks of a backing beyond the `StorageBackend`
/// contract. A backing that offers it lets the layer change an object in one
/// step; over any other backing the layer does the same work as ordered
/// single-record steps, with the same promise (the old object or the new one,
/// never a mix) and more leftovers.
///
/// Not exported by either barrel: a later change moves it onto the backend's
/// capability value.
abstract interface class ChunkStoreBacking {
  /// Record keys beginning with [prefix], no values read.
  Future<List<String>> listKeys(String prefix);

  /// Applies every put and every exact-key delete, all or nothing: a failure
  /// leaves every record as it was.
  Future<void> applyAtomically({
    required Map<String, ({Uint8List bytes, WriteOptions options})> puts,
    required List<String> deletes,
  });

  /// Replaces [key]'s content type and metadata with what [change] returns
  /// from the current ones, in one step, keeping its written time. Throws
  /// `FileNotFoundError` when [key] has no record.
  Future<void> changeMetadata(
    String key,
    ({String? contentType, Map<String, String> metadata}) Function(
      String? contentType,
      Map<String, String> metadata,
    )
    change,
  );
}
