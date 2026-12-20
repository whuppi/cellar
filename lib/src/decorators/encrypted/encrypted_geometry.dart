/// The codec of an encrypted object's geometry: how the header sizes, the
/// metadata sizes and the stored length give the plaintext size and chunk
/// count. Every shape that geometry ever had lives here.
library;

import 'package:cellar/src/core/reserved_metadata.dart'
    show metaEncryptionChunkSize, metaOriginalSize;

/// The geometry a stored encrypted object holds.
final class EncryptedGeometry {
  /// Builds one geometry answer.
  const EncryptedGeometry({
    required this.originalSize,
    required this.chunkCount,
    required this.source,
  });

  /// The plaintext size in bytes.
  final int originalSize;

  /// The number of ciphertext chunks.
  final int chunkCount;

  /// Where the size came from: the header or the ciphertext framing.
  final String source;
}

/// The geometry that follows from [storedSize] with frame [chunkSize],
/// [headerSize] and [macSize]. Null when the stored bytes are shorter than
/// their own framing.
({int originalSize, int chunkCount})? framedEncryptedGeometry({
  required int storedSize,
  required int chunkSize,
  required int headerSize,
  required int macSize,
}) {
  final payload = storedSize - headerSize;
  if (payload < macSize) return null;
  final unit = chunkSize + macSize;
  final chunkCount = (payload + unit - 1) ~/ unit;
  final lastUnit = payload - (chunkCount - 1) * unit;
  if (lastUnit < macSize) return null;
  return (
    originalSize: (chunkCount - 1) * chunkSize + (lastUnit - macSize),
    chunkCount: chunkCount,
  );
}

/// The answer of the metadata size lookup.
final class NamedGeometrySize {
  /// No metadata names a size.
  const NamedGeometrySize.none() : originalSize = null, invalidFraming = false;

  /// Metadata names [originalSize].
  const NamedGeometrySize.value(int this.originalSize) : invalidFraming = false;

  /// Metadata names a chunk size whose framing is shorter than the bytes.
  const NamedGeometrySize.invalid()
    : originalSize = null,
      invalidFraming = true;

  /// The plaintext size metadata names, or null.
  final int? originalSize;

  /// Whether a named chunk size could not frame the stored bytes.
  final bool invalidFraming;
}

/// The plaintext size [metadata] names with no byte read: `originalSize`
/// when present, else the size that follows from `cellar.encryptionChunkSize`
/// and [storedSize].
NamedGeometrySize namedEncryptedGeometrySize({
  required Map<String, String> metadata,
  required int storedSize,
  required int headerSize,
  required int macSize,
}) {
  final original = int.tryParse(metadata[metaOriginalSize] ?? '');
  if (original != null) return NamedGeometrySize.value(original);
  final chunkSize = int.tryParse(metadata[metaEncryptionChunkSize] ?? '');
  if (chunkSize == null || chunkSize <= 0) {
    return const NamedGeometrySize.none();
  }
  final geometry = framedEncryptedGeometry(
    storedSize: storedSize,
    chunkSize: chunkSize,
    headerSize: headerSize,
    macSize: macSize,
  );
  if (geometry != null) return NamedGeometrySize.value(geometry.originalSize);
  return const NamedGeometrySize.invalid();
}

/// Resolves the geometry from the header's numbers and the stored length:
/// the header's original size when above zero, else the framing that follows
/// from the stored length. Null when the framing is shorter than itself.
EncryptedGeometry? resolveEncryptedGeometry({
  required int headerOriginalSize,
  required int headerChunkSize,
  required int headerChunkCount,
  required int headerSize,
  required int storedSize,
  required int macSize,
}) {
  var originalSize = headerOriginalSize > 0 ? headerOriginalSize : 0;
  var chunkCount = originalSize > 0
      ? (originalSize + headerChunkSize - 1) ~/ headerChunkSize
      : headerChunkCount;
  var source = 'header';
  if (originalSize == 0 && headerChunkSize > 0 && storedSize - headerSize > 0) {
    final derived = framedEncryptedGeometry(
      storedSize: storedSize,
      chunkSize: headerChunkSize,
      headerSize: headerSize,
      macSize: macSize,
    );
    if (derived == null) return null;
    originalSize = derived.originalSize;
    chunkCount = derived.chunkCount;
    source = 'framed';
  }
  return EncryptedGeometry(
    originalSize: originalSize,
    chunkCount: chunkCount,
    source: source,
  );
}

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
