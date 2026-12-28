/// Where the chunks of a sealed body lie, from its length alone.
library;

import 'seal_constants.dart';

/// The chunks and the end mark of a body of one stored length.
///
/// It is a claim of the store until the last chunk and the end mark opened.
final class SealFrame {
  const SealFrame._({
    required this.storedLength,
    required this.chunkSize,
    required this.chunkCount,
    required this.plaintextLength,
  });

  /// The length of the body as it is stored.
  final int storedLength;

  /// The plaintext bytes in a full chunk.
  final int chunkSize;

  /// The number of data chunks.
  final int chunkCount;

  /// The number of plaintext bytes in all chunks.
  final int plaintextLength;

  /// Where the end mark begins in the body.
  int get endMarkOffset => storedLength - sealTagLength;

  /// Where chunk [index] lies in the body, its tag included.
  ({int offset, int length}) chunkSpan(int index) {
    RangeError.checkValueInInterval(index, 0, chunkCount - 1, 'index');
    final unit = chunkSize + sealTagLength;
    final offset = index * unit;
    final length = index < chunkCount - 1 ? unit : endMarkOffset - offset;
    return (offset: offset, length: length);
  }

  /// The chunk that holds the plaintext byte at [plaintextOffset].
  int chunkOf(int plaintextOffset) => plaintextOffset ~/ chunkSize;
}

/// The frame of a body of [storedLength] bytes, or null when no sealed body
/// has that length.
SealFrame? sealFrame({required int storedLength, required int chunkExponent}) {
  if (storedLength < sealLeastBody || storedLength > sealMaxStoredLength) {
    return null;
  }
  final chunkSize = _chunkSizeOf(chunkExponent);
  final body = storedLength - sealTagLength;
  final unit = chunkSize + sealTagLength;
  final count = (body + unit - 1) ~/ unit;
  // A chunk holds a tag and at least one byte.
  if (count > 0 && body - (count - 1) * unit <= sealTagLength) return null;
  final plaintextLength = body - sealTagLength * count;
  if (plaintextLength > sealMaxPlaintext) return null;
  return SealFrame._(
    storedLength: storedLength,
    chunkSize: chunkSize,
    chunkCount: count,
    plaintextLength: plaintextLength,
  );
}

/// The stored length of a sealed body of [plaintextLength] bytes.
int sealStoredLength({
  required int plaintextLength,
  required int chunkExponent,
}) {
  if (plaintextLength < 0) {
    throw ArgumentError.value(
      plaintextLength,
      'plaintextLength',
      'is negative',
    );
  }
  final chunkSize = _chunkSizeOf(chunkExponent);
  final count = (plaintextLength + chunkSize - 1) ~/ chunkSize;
  return plaintextLength + sealTagLength * (count + 1);
}

int _chunkSizeOf(int chunkExponent) {
  if (chunkExponent < sealMinChunkExponent ||
      chunkExponent > sealMaxChunkExponent) {
    throw ArgumentError.value(
      chunkExponent,
      'chunkExponent',
      'is not 12 to 24',
    );
  }
  var size = 1;
  for (var i = 0; i < chunkExponent; i++) {
    size *= 2;
  }
  return size;
}
