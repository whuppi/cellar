import 'dart:convert';
import 'dart:math' show Random;
import 'dart:typed_data';

import 'package:cellar/cellar.dart';

/// Trivial [ObjectEncryptor] for tests. NOT secure; just structured enough
/// to exercise EncryptedBackend's contract.
///
/// "Encryption" is XOR with the key and the nonce. Header carries:
///   - 4 magic bytes ("FAKE")
///   - 8 bytes original size (little-endian)
///   - 4 bytes chunk size (little-endian)
///   - 16 bytes nonce (random)
/// Per-chunk MAC: a 4-byte hash, see [macOf]. The nonce that [parseHeader]
/// reports is the whole header, so the MAC can cover it.
class FakeEncryptor implements ObjectEncryptor {
  FakeEncryptor({this.streamChunkSize = 262144});
  static const _magic = [0x46, 0x41, 0x4B, 0x45]; // "FAKE"

  /// Chunk size used regardless of the per-call parameter — lets tests
  /// exercise multi-chunk framing with small payloads. The header records
  /// whatever was used, so every decrypt path stays coherent.
  final int streamChunkSize;

  @override
  int get headerSize => 32; // 4 magic + 8 size + 4 chunk + 16 nonce

  @override
  int get chunkMacSize => 4;

  Uint8List _xor(Uint8List bytes, Object key, Uint8List header) {
    final k = _keyBytes(key);
    final out = Uint8List(bytes.length);
    for (var i = 0; i < bytes.length; i++) {
      out[i] = bytes[i] ^ k[i % k.length] ^ header[16 + i % 16];
    }
    return out;
  }

  Uint8List _keyBytes(Object key) {
    if (key is List<int>) return Uint8List.fromList(key);
    return Uint8List.fromList(utf8.encode(key.toString()));
  }

  /// The MAC of one chunk. It covers the encryption key, the header, the
  /// chunk's place, whether it is the last one, and its bytes in their order.
  /// A fault of the encryptor battery leaves one of them out.
  Uint8List macOf({
    required Object key,
    required Uint8List header,
    required int index,
    required bool last,
    required Uint8List body,
  }) {
    var hash = 17;
    void add(int byte) => hash = (hash * 65599 + byte + 1) & 0xFFFFFFFF;
    _keyBytes(key).forEach(add);
    header.forEach(add);
    add(index);
    add(last ? 1 : 0);
    body.forEach(add);
    return Uint8List(4)..buffer.asByteData().setUint32(0, hash);
  }

  Uint8List _writeHeader(int originalSize, int chunkSize, Uint8List nonce) {
    final h = Uint8List(headerSize);
    h.setRange(0, 4, _magic);
    final size = ByteData.view(h.buffer);
    // dart2js has no 64-bit accessors — write as two 32-bit halves
    // (little-endian: low word first). Self-consistent with the read.
    size.setUint32(4, originalSize % 0x100000000, Endian.little);
    size.setUint32(8, originalSize ~/ 0x100000000, Endian.little);
    size.setUint32(12, chunkSize, Endian.little);
    h.setRange(16, 32, nonce);
    return h;
  }

  static final _random = Random();

  /// The 16 bytes of a new header's nonce.
  Uint8List newNonce() =>
      Uint8List.fromList([for (var i = 0; i < 16; i++) _random.nextInt(256)]);

  @override
  Future<Uint8List> encryptBytes(
    Uint8List plaintext,
    Object key, {
    int chunkSize = 262144,
  }) async {
    final effectiveChunk = streamChunkSize;
    final nonce = newNonce();
    final out = BytesBuilder();
    final header = _writeHeader(plaintext.length, effectiveChunk, nonce);
    out.add(header);
    var offset = 0;
    var chunkIndex = 0;
    while (offset < plaintext.length) {
      final end = (offset + effectiveChunk).clamp(0, plaintext.length);
      final chunk = Uint8List.sublistView(plaintext, offset, end);
      final encrypted = _xor(chunk, key, header);
      out.add(encrypted);
      out.add(
        macOf(
          key: key,
          header: header,
          index: chunkIndex,
          last: end == plaintext.length,
          body: encrypted,
        ),
      );
      offset = end;
      chunkIndex++;
    }
    if (chunkIndex == 0) {
      // Empty plaintext still writes one empty final chunk (MAC only) —
      // mirrors the real encryptor's framing so geometry paths see it.
      out.add(
        macOf(
          key: key,
          header: header,
          index: 0,
          last: true,
          body: Uint8List(0),
        ),
      );
    }
    return out.takeBytes();
  }

  @override
  Stream<List<int>> encryptStream(
    Stream<List<int>> plaintext,
    Object key, {
    int chunkSize = 262144,
  }) async* {
    final effectiveChunk = streamChunkSize;
    final nonce = newNonce();
    // Provisional header — originalSize=0 because we don't know yet.
    final header = _writeHeader(0, effectiveChunk, nonce);
    yield header;
    final buffer = BytesBuilder();
    var chunkIndex = 0;
    await for (final piece in plaintext) {
      buffer.add(piece);
      // A full chunk is sent only when more bytes follow it, so the chunk
      // that ends the stream is known to be the last one.
      while (buffer.length > effectiveChunk) {
        final all = buffer.takeBytes();
        final chunk = Uint8List.sublistView(all, 0, effectiveChunk);
        final rest = Uint8List.sublistView(all, effectiveChunk);
        final encrypted = _xor(chunk, key, header);
        yield encrypted;
        yield macOf(
          key: key,
          header: header,
          index: chunkIndex,
          last: false,
          body: encrypted,
        );
        chunkIndex++;
        buffer.add(rest);
      }
    }
    if (buffer.isNotEmpty) {
      final tail = buffer.takeBytes();
      final encrypted = _xor(tail, key, header);
      yield encrypted;
      yield macOf(
        key: key,
        header: header,
        index: chunkIndex,
        last: true,
        body: encrypted,
      );
    } else if (chunkIndex == 0) {
      // Empty stream: one empty final chunk, same as encryptBytes.
      yield macOf(
        key: key,
        header: header,
        index: 0,
        last: true,
        body: Uint8List(0),
      );
    }
  }

  EncryptionHeader _parse(Uint8List header) {
    if (header.length < headerSize) {
      throw InvalidHeaderError('(unknown)', cause: 'short header');
    }
    for (var i = 0; i < 4; i++) {
      if (header[i] != _magic[i]) {
        throw InvalidHeaderError('(unknown)', cause: 'bad magic');
      }
    }
    final size = ByteData.view(header.buffer);
    final originalSize =
        size.getUint32(4, Endian.little) +
        size.getUint32(8, Endian.little) * 0x100000000;
    final chunkSize = size.getUint32(12, Endian.little);
    final nonce = Uint8List.fromList(header.sublist(0, headerSize));
    final chunkCount = chunkSize == 0
        ? 0
        : (originalSize + chunkSize - 1) ~/ chunkSize;
    return EncryptionHeader(
      chunkSize: chunkSize,
      originalSize: originalSize,
      nonce: nonce,
      headerSize: headerSize,
      chunkCount: chunkCount,
    );
  }

  @override
  EncryptionHeader parseHeader(Uint8List headerBytes) => _parse(headerBytes);

  @override
  Future<Uint8List> decryptChunk(
    Uint8List chunkWithMac,
    Object key,
    Uint8List nonce,
    int chunkIndex, {
    required bool isFinalChunk,
  }) async {
    final macStart = chunkWithMac.length - chunkMacSize;
    // macStart == 0 is the empty final chunk of a zero-byte file.
    if (macStart < 0) {
      throw ChunkVerificationError('(unknown)', chunkIndex);
    }
    final body = Uint8List.sublistView(chunkWithMac, 0, macStart);
    final mac = Uint8List.sublistView(chunkWithMac, macStart);
    final expected = macOf(
      key: key,
      header: nonce,
      index: chunkIndex,
      last: isFinalChunk,
      body: body,
    );
    for (var i = 0; i < chunkMacSize; i++) {
      if (mac[i] != expected[i]) {
        throw ChunkVerificationError('(unknown)', chunkIndex);
      }
    }
    return _xor(body, key, nonce);
  }

  @override
  Future<Uint8List> decryptBytes(Uint8List ciphertext, Object key) async {
    if (ciphertext.length < headerSize) {
      throw const InvalidHeaderError('(unknown)', cause: 'short header');
    }
    final header = _parse(Uint8List.sublistView(ciphertext, 0, headerSize));
    final unit = header.chunkSize + chunkMacSize;
    final out = BytesBuilder();
    var offset = headerSize;
    // The end of the bytes says which chunk is the last. A header alone gives
    // an empty last chunk, which has no MAC and fails.
    for (var i = 0; ; i++) {
      final isLast = offset + unit >= ciphertext.length;
      final end = isLast ? ciphertext.length : offset + unit;
      out.add(
        await decryptChunk(
          Uint8List.sublistView(ciphertext, offset, end),
          key,
          header.nonce,
          i,
          isFinalChunk: isLast,
        ),
      );
      offset = end;
      if (isLast) break;
    }
    return out.takeBytes();
  }

  @override
  Stream<List<int>> decryptStream(
    Stream<List<int>> ciphertext,
    Object key,
  ) async* {
    final builder = BytesBuilder();
    await for (final chunk in ciphertext) {
      builder.add(chunk);
    }
    yield await decryptBytes(builder.takeBytes(), key);
  }

  @override
  bool isEncrypted(Uint8List bytes) {
    if (bytes.length < 4) return false;
    for (var i = 0; i < 4; i++) {
      if (bytes[i] != _magic[i]) return false;
    }
    return true;
  }
}

/// Trivial [EncryptionKeyResolver] for tests. Returns the same key for
/// every storage key. For per-key resolution tests, use [MapKeyResolver].
class FixedKeyResolver implements EncryptionKeyResolver {
  const FixedKeyResolver(this.key);
  final Object key;

  @override
  Future<Object?> resolveKey(String storageKey) async => key;

  @override
  void clearCache() {}
}

/// Per-storage-key resolver: returns `keys[storageKey]`, or null for any
/// key not in the map — models a resolver that only covers part of the
/// keyspace (locked profile, foreign tenant, missing mapping).
class MapKeyResolver implements EncryptionKeyResolver {
  const MapKeyResolver(this.keys);
  final Map<String, Object> keys;

  @override
  Future<Object?> resolveKey(String storageKey) async => keys[storageKey];

  @override
  void clearCache() {}
}
