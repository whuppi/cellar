/// The text an answer and a dump line are written in, and the two hashes a
/// dump prints. The model and a backend both answer through these functions,
/// so two answers are equal exactly when their text is, and a read is also
/// compared byte for byte ([Answer.matches]).
library;

import 'dart:typed_data';

/// 2^32, the modulus of every 32-bit value below.
const int _word = 4294967296;

// The 32-bit arithmetic below is written for compilers whose integers are not
// 64-bit (dart2js). A product is split into 16-bit halves so that every
// intermediate stays under 2^53, and a bit operation only sees a value under
// 2^32, where the browser compiler's 32-bit operators are exact after the
// final modulus.

/// The product of [a] and [b] modulo 2^32.
int _mul(int a, int b) =>
    ((a * (b ~/ 65536)) % 65536 * 65536 + a * (b % 65536)) % _word;

/// [x] rotated left by [r] bits, for 0 < [r] < 32.
int _rotl(int x, int r) => (x * (1 << r)) % _word + x ~/ (1 << (32 - r));

/// The exclusive or of [a] and [b] as a 32-bit value.
int _xor(int a, int b) => (a ^ b) % _word;

/// The 32-bit FNV-1a hash of [bytes].
int fnv1a32(Uint8List bytes) {
  var hash = 2166136261;
  for (final byte in bytes) {
    hash = _xor(hash, byte);
    hash = (_mul(hash, 0x01000193)) % _word;
  }
  return hash;
}

/// The 32-bit MurmurHash3 (x86 variant) of [bytes] with [seed].
int murmur3x86_32(Uint8List bytes, {int seed = 0x9747b28c}) {
  const c1 = 0xcc9e2d51;
  const c2 = 0x1b873593;
  var h = seed;
  final blocks = bytes.length ~/ 4;
  for (var block = 0; block < blocks; block++) {
    final at = block * 4;
    var k =
        bytes[at] +
        bytes[at + 1] * 256 +
        bytes[at + 2] * 65536 +
        bytes[at + 3] * 16777216;
    k = _rotl(_mul(k, c1), 15);
    k = _mul(k, c2);
    h = _xor(h, k);
    h = _rotl(h, 13);
    h = (_mul(h, 5) + 0xe6546b64) % _word;
  }
  final rest = bytes.length % 4;
  if (rest > 0) {
    var k = 0;
    var scale = 1;
    for (var i = 0; i < rest; i++) {
      k += bytes[blocks * 4 + i] * scale;
      scale *= 256;
    }
    k = _rotl(_mul(k, c1), 15);
    k = _mul(k, c2);
    h = _xor(h, k);
  }
  h = _xor(h, bytes.length % _word);
  h = _xor(h, h ~/ 65536);
  h = _mul(h, 0x85ebca6b);
  h = _xor(h, h ~/ 8192);
  h = _mul(h, 0xc2b2ae35);
  h = _xor(h, h ~/ 65536);
  return h;
}

String _hex32(int value) => value.toRadixString(16).padLeft(8, '0');

/// The two hashes of [bytes], one 32-bit FNV-1a and one 32-bit MurmurHash3, as
/// eight hex digits each. Together they are 64 bits of evidence that the bytes
/// are the same across processes.
String hashText(Uint8List bytes) =>
    'fnv=${_hex32(fnv1a32(bytes))} mur=${_hex32(murmur3x86_32(bytes))}';

String _metaText(Map<String, String> metadata) {
  final names = metadata.keys.toList()..sort();
  return '{${[for (final name in names) '$name=${metadata[name]}'].join(',')}}';
}

/// The text of the facts of an object.
String infoText({
  required int size,
  required String? contentType,
  required Map<String, String> metadata,
}) => 'size=$size type=${contentType ?? '-'} meta=${_metaText(metadata)}';

/// The answer to a read: the facts of the bytes and their two hashes.
String bytesText(Uint8List bytes) =>
    'bytes size=${bytes.length} ${hashText(bytes)}';

/// One line of a store dump: the key, its facts and the hashes of its bytes.
String dumpLine(
  String key,
  Uint8List bytes,
  String? contentType,
  Map<String, String> metadata,
) =>
    '$key ${infoText(size: bytes.length, contentType: contentType, metadata: metadata)} '
    '${hashText(bytes)}';

/// What one op answered: its text, and for a read the bytes themselves, so that
/// a read is compared byte for byte.
final class Answer {
  const Answer(this.text, [this.bytes]) : defectId = null, detail = null;

  /// An answer a known defect of a release gives: the error the release throws,
  /// marked with the defect's id.
  const Answer.defect(this.text, this.defectId) : bytes = null, detail = null;

  /// An error a store threw: [text] is the answer, and [detail] says what the
  /// error carries in full, its cause included. The detail is for a failure
  /// report and never compared.
  const Answer.thrown(this.text, this.detail) : bytes = null, defectId = null;

  /// The text of the answer, the same text a model and a backend both give.
  final String text;

  /// What a thrown error says in full, or null for an answer that is no error.
  final String? detail;

  /// The bytes of a read, or null for any other op.
  final Uint8List? bytes;

  /// The id of the known defect this answer follows, or null.
  final String? defectId;

  /// Whether [other] is the same answer: equal text and, for a read, equal
  /// bytes.
  bool matches(Answer other) {
    if (text != other.text) return false;
    final mine = bytes;
    final theirs = other.bytes;
    if (mine == null || theirs == null) return mine == theirs;
    if (mine.length != theirs.length) return false;
    for (var i = 0; i < mine.length; i++) {
      if (mine[i] != theirs[i]) return false;
    }
    return true;
  }
}
