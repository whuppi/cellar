/// The encryption of the compat stores under the 2.x API: [compatEncryptionV2],
/// which seals with a cipher of its own and reads what 1.0.0 encrypted.
///
/// [TestObjectEncryptorV2] is the test encryptor as today's `ObjectEncryptor`: a
/// thin form over `core/test_encryptor.dart`, which writes the bytes. The bytes
/// are the same for the same plaintext and key as the 1.0.0 form in
/// `api_1/encryptor.dart.in`.
///
/// The test encryptor's MAC does not cover finality, so `isFinalChunk` is read
/// and ignored.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:cellar/cellar.dart';

import '../core/ops.dart' show apiTwoChunkSize;
import '../core/test_encryptor.dart';

/// One key for every storage key, as the 1.0.0 stores have.
final class _OneKeyV2 implements EncryptionKeyResolver {
  const _OneKeyV2();

  @override
  Future<Object?> resolveKey(String storageKey) async => testEncryptionKey;

  @override
  void clearCache() {}
}

/// The settings a compat store is opened with, by the build that writes it and
/// by the one that continues it.
CellarEncryption compatEncryptionV2() => CellarEncryption(
  cipher: const TestSealCipherV2(),
  wrappingKeys: WrappingKeys.single(
    WrappingKey('compat', Uint8List.fromList(List.filled(32, 7))),
  ),
  chunkSize: apiTwoChunkSize,
  encryptorFormat: EncryptorFormat(
    encryptor: const TestObjectEncryptorV2(),
    keyResolver: const _OneKeyV2(),
  ),
);

/// A cipher with no package behind it, since the runner's package has
/// cellar alone. It keeps the promises of [SealCipher] and hides nothing: a
/// keystream and a 16-byte tag from a small hash. Never use it for data.
final class TestSealCipherV2 implements SealCipher {
  /// The cipher of the compat stores.
  const TestSealCipherV2();

  @override
  int get id => 200;

  @override
  int get nonceLength => 12;

  /// Four 32-bit words over [parts], each part with its length in front.
  static Uint8List _hash(List<List<int>> parts) {
    final words = [0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a];
    void add(int byte) {
      for (var w = 0; w < 4; w++) {
        final mixed = (words[w] ^ (byte + w * 41)) * (65599 + w * 2);
        words[w] = ((mixed & 0xffffffff) ^ (words[(w + 1) & 3] >>> 7));
      }
    }

    for (final part in parts) {
      for (var shift = 0; shift < 32; shift += 8) {
        add((part.length >>> shift) & 0xff);
      }
      part.forEach(add);
    }
    // The last bytes reach every word too.
    for (var i = 0; i < 16; i++) {
      add(i);
    }
    final out = ByteData(16);
    for (var w = 0; w < 4; w++) {
      out.setUint32(w * 4, words[w]);
    }
    return out.buffer.asUint8List();
  }

  static Uint8List _stream(Uint8List key, Uint8List nonce, Uint8List bytes) {
    final out = Uint8List(bytes.length);
    for (var at = 0; at < bytes.length; at += 16) {
      final block = _hash([key, nonce, utf8.encode('stream $at')]);
      for (var i = at; i < bytes.length && i < at + 16; i++) {
        out[i] = bytes[i] ^ block[i - at];
      }
    }
    return out;
  }

  static Uint8List _tag(
    Uint8List key,
    Uint8List nonce,
    Uint8List cipher,
    Uint8List data,
  ) => _hash([key, utf8.encode('tag'), nonce, data, cipher]);

  void _check(Uint8List nonce) {
    if (nonce.length != nonceLength) {
      throw ArgumentError.value(nonce.length, 'nonce', 'is $nonceLength bytes');
    }
  }

  @override
  CipherKey importKey(Uint8List keyBytes) {
    if (keyBytes.length != 32) {
      throw ArgumentError.value(keyBytes.length, 'keyBytes', 'is 32 bytes');
    }
    return _KeyV2(Uint8List.fromList(keyBytes));
  }

  @override
  Uint8List seal(
    CipherKey cipherKey,
    Uint8List nonce,
    Uint8List plaintext,
    Uint8List associatedData,
  ) {
    _check(nonce);
    final key = (cipherKey as _KeyV2).bytes;
    final cipher = _stream(key, nonce, plaintext);
    return Uint8List(cipher.length + 16)
      ..setAll(0, cipher)
      ..setAll(cipher.length, _tag(key, nonce, cipher, associatedData));
  }

  @override
  Uint8List open(
    CipherKey cipherKey,
    Uint8List nonce,
    Uint8List sealed,
    Uint8List associatedData,
  ) {
    _check(nonce);
    final end = sealed.length - 16;
    if (end < 0) throw const SealAuthenticationError();
    final key = (cipherKey as _KeyV2).bytes;
    final cipher = Uint8List.sublistView(sealed, 0, end);
    final tag = _tag(key, nonce, cipher, associatedData);
    var differs = 0;
    for (var i = 0; i < 16; i++) {
      differs |= tag[i] ^ sealed[end + i];
    }
    if (differs != 0) throw const SealAuthenticationError();
    return _stream(key, nonce, cipher);
  }
}

final class _KeyV2 implements CipherKey {
  _KeyV2(this.bytes);

  final Uint8List bytes;

  @override
  void dispose() {}
}

/// Today's [ObjectEncryptor] over the test encryptor. The `chunkSize` argument is
/// ignored: every run uses [testChunkSize].
final class TestObjectEncryptorV2 implements ObjectEncryptor {
  const TestObjectEncryptorV2();

  @override
  int get headerSize => testHeaderSize;

  @override
  int get chunkMacSize => testMacSize;

  @override
  Stream<List<int>> encryptStream(
    Stream<List<int>> plaintext,
    Object key, {
    int chunkSize = ObjectEncryptor.defaultChunkSize,
  }) async* {
    final builder = BytesBuilder(copy: false);
    await for (final piece in plaintext) {
      builder.add(piece);
    }
    yield testEncryptBytes(builder.takeBytes(), key);
  }

  @override
  Future<Uint8List> encryptBytes(
    Uint8List plaintext,
    Object key, {
    int chunkSize = ObjectEncryptor.defaultChunkSize,
  }) async => testEncryptBytes(plaintext, key);

  @override
  Stream<List<int>> decryptStream(
    Stream<List<int>> ciphertext,
    Object key,
  ) async* {
    final builder = BytesBuilder(copy: false);
    await for (final piece in ciphertext) {
      builder.add(piece);
    }
    yield await decryptBytes(builder.takeBytes(), key);
  }

  @override
  Future<Uint8List> decryptChunk(
    Uint8List chunkWithMac,
    Object key,
    Uint8List nonce,
    int chunkIndex, {
    required bool isFinalChunk,
  }) async {
    try {
      return testDecryptChunk(chunkWithMac, key, nonce, chunkIndex);
    } on FormatException {
      throw ChunkVerificationError('(unknown)', chunkIndex);
    }
  }

  @override
  Future<Uint8List> decryptBytes(Uint8List ciphertext, Object key) async {
    final header = parseHeader(ciphertext);
    final unit = header.chunkSize + chunkMacSize;
    final out = BytesBuilder(copy: false);
    // The end of the bytes says how many chunks there are.
    for (var index = 0; ; index++) {
      final at = headerSize + index * unit;
      final isFinal = at + unit >= ciphertext.length;
      out.add(
        await decryptChunk(
          Uint8List.sublistView(
            ciphertext,
            at,
            isFinal ? ciphertext.length : at + unit,
          ),
          key,
          header.nonce,
          index,
          isFinalChunk: isFinal,
        ),
      );
      if (isFinal) return out.takeBytes();
    }
  }

  @override
  EncryptionHeader parseHeader(Uint8List headerBytes) {
    final TestHeader header;
    try {
      header = testParseHeader(headerBytes);
    } on FormatException catch (error) {
      throw InvalidHeaderError('(unknown)', cause: error);
    }
    return EncryptionHeader(
      chunkSize: header.chunkSize,
      originalSize: header.originalSize,
      nonce: header.nonce,
      headerSize: header.headerSize,
      chunkCount: header.chunkCount,
    );
  }

  @override
  bool isEncrypted(Uint8List bytes) => testIsEncrypted(bytes);
}

/// The encryptor the encrypt check runs through (run.dart.in). Api 2 has no
/// encrypt check: run_tag.sh refuses it, so this is never called.
dynamic checkEncryptor() =>
    throw UnsupportedError('api 2 has no encrypt check');
