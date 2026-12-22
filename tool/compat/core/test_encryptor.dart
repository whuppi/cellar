/// The deterministic test encryptor of the compat runs. Its bytes are the layout of
/// the 1.0.0 fixture encryptor (`test/fixtures/stores/chunked/format_1/at_1.0.0/
/// fixture.dart`): a 32-byte header (magic `FAKE`, the original size as two
/// little-endian 32-bit halves, the chunk size, the 16-byte nonce), then each chunk
/// XORed with the key and followed by a 4-byte sum MAC.
///
/// It is NOT secure. It exists so that two builds with two different encryptor
/// interfaces (1.0.0's `FileEncryptor`, today's `ObjectEncryptor`) write the same
/// bytes for the same plaintext, which tool/compat/api_1 and tool/compat/api_2 wrap
/// in their thin forms. The nonce is a constant and the chunk size is fixed at
/// [testChunkSize], so the output depends on the plaintext and the key alone.
library;

import 'dart:convert';
import 'dart:typed_data';

/// The chunk size every run uses, whatever the caller asks for. It is small so a
/// body of a few hundred bytes spans several chunks.
const int testChunkSize = 64;

/// Bytes in the header.
const int testHeaderSize = 32;

/// Bytes after each chunk.
const int testMacSize = 4;

/// The key every encrypted run uses, for every storage key.
const String testEncryptionKey = 'compat-key';

const List<int> _magic = [0x46, 0x41, 0x4B, 0x45];

final Uint8List _nonce = Uint8List.fromList([
  for (var i = 0; i < 16; i++) (i * 17 + 3) & 0xFF,
]);

/// The parsed header, the same record the 1.0.0 and today's interfaces return.
typedef TestHeader = ({
  int chunkSize,
  int originalSize,
  Uint8List nonce,
  int headerSize,
  int chunkCount,
});

Uint8List _keyBytes(Object key) => key is List<int>
    ? Uint8List.fromList(key)
    : Uint8List.fromList(utf8.encode(key.toString()));

Uint8List _xor(Uint8List bytes, Object key) {
  final k = _keyBytes(key);
  final out = Uint8List(bytes.length);
  for (var i = 0; i < bytes.length; i++) {
    out[i] = bytes[i] ^ k[i % k.length];
  }
  return out;
}

Uint8List _mac(Uint8List nonce, int chunkIndex, Uint8List body) {
  var sum = 0;
  for (final b in nonce) {
    sum = (sum + b) & 0xFFFFFFFF;
  }
  sum = (sum + chunkIndex) & 0xFFFFFFFF;
  for (final b in body) {
    sum = (sum + b) & 0xFFFFFFFF;
  }
  return Uint8List.fromList([
    (sum >> 24) & 0xFF,
    (sum >> 16) & 0xFF,
    (sum >> 8) & 0xFF,
    sum & 0xFF,
  ]);
}

Uint8List _header(int originalSize) {
  final h = Uint8List(testHeaderSize);
  h.setRange(0, 4, _magic);
  final view = ByteData.view(h.buffer);
  view.setUint32(4, originalSize % 0x100000000, Endian.little);
  view.setUint32(8, originalSize ~/ 0x100000000, Endian.little);
  view.setUint32(12, testChunkSize, Endian.little);
  h.setRange(16, 32, _nonce);
  return h;
}

/// The whole ciphertext of [plaintext] under [key]. An empty plaintext is one empty
/// final chunk, which is a MAC alone.
Uint8List testEncryptBytes(Uint8List plaintext, Object key) {
  final out = BytesBuilder(copy: false)..add(_header(plaintext.length));
  var offset = 0;
  var index = 0;
  do {
    final end = offset + testChunkSize < plaintext.length
        ? offset + testChunkSize
        : plaintext.length;
    final body = _xor(Uint8List.sublistView(plaintext, offset, end), key);
    out
      ..add(body)
      ..add(_mac(_nonce, index, body));
    offset = end;
    index++;
  } while (offset < plaintext.length);
  return out.takeBytes();
}

/// Parses the header at the start of [bytes].
TestHeader testParseHeader(Uint8List bytes) {
  if (bytes.length < testHeaderSize) {
    throw const FormatException('the header is short');
  }
  for (var i = 0; i < 4; i++) {
    if (bytes[i] != _magic[i]) throw const FormatException('bad magic');
  }
  final view = ByteData.sublistView(bytes, 0, testHeaderSize);
  final size =
      view.getUint32(4, Endian.little) +
      view.getUint32(8, Endian.little) * 0x100000000;
  final chunkSize = view.getUint32(12, Endian.little);
  final chunkCount = size == 0 ? 1 : (size + chunkSize - 1) ~/ chunkSize;
  return (
    chunkSize: chunkSize,
    originalSize: size,
    nonce: Uint8List.fromList(bytes.sublist(16, testHeaderSize)),
    headerSize: testHeaderSize,
    chunkCount: chunkCount,
  );
}

/// The plaintext of [ciphertext] under [key]. Throws [FormatException] when a
/// chunk's MAC does not verify.
Uint8List testDecryptBytes(Uint8List ciphertext, Object key) {
  final header = testParseHeader(ciphertext);
  final out = BytesBuilder(copy: false);
  var offset = testHeaderSize;
  for (var i = 0; i < header.chunkCount; i++) {
    final remaining = header.originalSize - i * header.chunkSize;
    final length = remaining < header.chunkSize ? remaining : header.chunkSize;
    out.add(
      testDecryptChunk(
        Uint8List.sublistView(
          ciphertext,
          offset,
          offset + length + testMacSize,
        ),
        key,
        header.nonce,
        i,
      ),
    );
    offset += length + testMacSize;
  }
  return out.takeBytes();
}

/// The plaintext of one chunk: its body and MAC, verified against [nonce] and
/// [chunkIndex]. Throws [FormatException] when the MAC does not verify.
Uint8List testDecryptChunk(
  Uint8List chunkWithMac,
  Object key,
  Uint8List nonce,
  int chunkIndex,
) {
  final macStart = chunkWithMac.length - testMacSize;
  if (macStart < 0) throw const FormatException('the chunk has no MAC');
  final body = Uint8List.sublistView(chunkWithMac, 0, macStart);
  final mac = Uint8List.sublistView(chunkWithMac, macStart);
  final expected = _mac(nonce, chunkIndex, body);
  for (var i = 0; i < testMacSize; i++) {
    if (mac[i] != expected[i]) {
      throw FormatException('chunk $chunkIndex does not verify');
    }
  }
  return _xor(body, key);
}

/// Whether [bytes] begins with the magic.
bool testIsEncrypted(Uint8List bytes) {
  if (bytes.length < 4) return false;
  for (var i = 0; i < 4; i++) {
    if (bytes[i] != _magic[i]) return false;
  }
  return true;
}

/// A plaintext of [length] bytes that depends on [salt], the same pattern the
/// generator's bodies use.
Uint8List testPattern(int length, int salt) =>
    Uint8List.fromList([for (var i = 0; i < length; i++) (i * 7 + salt) % 251]);

/// The plaintexts the encryptor check encrypts: empty, one byte, and lengths on
/// either side of the chunk size.
List<Uint8List> testEncryptorCheckInputs() => [
  for (final (i, n) in [0, 1, 63, 64, 65, 200].indexed) testPattern(n, i + 1),
];

/// Lowercase hex of [bytes].
String testHex(List<int> bytes) =>
    [for (final b in bytes) b.toRadixString(16).padLeft(2, '0')].join();
