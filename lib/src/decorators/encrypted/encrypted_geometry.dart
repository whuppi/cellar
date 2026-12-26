/// The codec of an encrypted object's geometry: how the header sizes, the
/// metadata sizes and the stored length give the plaintext size and chunk
/// count. Every shape that geometry ever had lives here.
library;

import 'package:cellar/src/rules/reserved_metadata.dart'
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
  // No write names a size below 0, so such a value is damage and names none.
  if (original != null && original >= 0) {
    return NamedGeometrySize.value(original);
  }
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

/// Whether an object of [storedSize] bytes can be the ciphertext of a plaintext
/// of [originalSize] bytes: it is longer by one header and a whole number of
/// MACs, one for each chunk, and a chunk holds at least one byte (an empty
/// plaintext has one empty chunk, or none where an earlier build stored a header
/// alone). The chunk size is not known here, so an unencrypted object that is
/// longer by exactly such a length passes too.
bool mayFrame({
  required int storedSize,
  required int originalSize,
  required int headerSize,
  required int macSize,
}) {
  final macs = storedSize - headerSize - originalSize;
  if (macs < 0 || macs % macSize != 0) return false;
  if (originalSize == 0) return macs <= macSize;
  return macs >= macSize && macs <= macSize * originalSize;
}
