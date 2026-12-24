/// The geometry record codec, moved out of `lib/` in step 7: its only user is the
/// record corpus guard, which reads the corpus records under
/// `test/fixtures/records/encryption_geometry/`. Nothing in `lib/` calls it, so
/// nothing it describes is written.
library;

import 'package:cellar/src/rules/reserved_metadata.dart';

/// One stored geometry record as the corpus holds it.
final class EncryptedGeometryRecord {
  /// Builds a parsed geometry record.
  const EncryptedGeometryRecord({
    required this.headerOriginalSize,
    required this.headerChunkSize,
    required this.headerChunkCount,
    required this.headerSize,
    required this.macSize,
    required this.storedSize,
    required this.metadata,
    required this.extra,
  });

  /// The header's original size.
  final int headerOriginalSize;

  /// The header's chunk size.
  final int headerChunkSize;

  /// The header's chunk count.
  final int headerChunkCount;

  /// The header's byte size.
  final int headerSize;

  /// The MAC bytes per chunk.
  final int macSize;

  /// The stored ciphertext length.
  final int storedSize;

  /// The object's metadata map.
  final Map<String, String> metadata;

  /// Fields of the geometry record this build does not know.
  final Map<String, Object?> extra;
}

int _int(Object? value) =>
    value is int ? value : (value is num ? value.toInt() : 0);

/// Parses one geometry record map.
EncryptedGeometryRecord parseEncryptedGeometryRecord(Map<String, Object?> raw) {
  final header = raw['header'] is Map
      ? (raw['header']! as Map).cast<String, Object?>()
      : const <String, Object?>{};
  final metadataRaw = raw['metadata'];
  final metadata = <String, String>{};
  if (metadataRaw is Map) {
    for (final entry in metadataRaw.entries) {
      if (entry.key is String && entry.value != null) {
        metadata[entry.key as String] = '${entry.value}';
      }
    }
  }
  final extra = <String, Object?>{};
  for (final entry in raw.entries) {
    if (entry.key != 'header' &&
        entry.key != 'headerSize' &&
        entry.key != 'macSize' &&
        entry.key != 'storedSize' &&
        entry.key != 'metadata') {
      extra[entry.key] = entry.value;
    }
  }
  return EncryptedGeometryRecord(
    headerOriginalSize: _int(header[metaOriginalSize]),
    headerChunkSize: _int(header['chunkSize']),
    headerChunkCount: _int(header['chunkCount']),
    headerSize: _int(raw['headerSize']),
    macSize: _int(raw['macSize']),
    storedSize: _int(raw['storedSize']),
    metadata: metadata,
    extra: extra,
  );
}

/// Encodes a geometry record map, keeping its unknown fields.
Map<String, Object?> encodeEncryptedGeometryRecord(
  EncryptedGeometryRecord record,
) => {
  ...record.extra,
  'header': {
    metaOriginalSize: record.headerOriginalSize,
    'chunkSize': record.headerChunkSize,
    'chunkCount': record.headerChunkCount,
  },
  'headerSize': record.headerSize,
  'macSize': record.macSize,
  'storedSize': record.storedSize,
  'metadata': record.metadata,
};
