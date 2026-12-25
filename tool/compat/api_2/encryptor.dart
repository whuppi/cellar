/// The test encryptor as today's `ObjectEncryptor`: a thin form over
/// `core/test_encryptor.dart`, which writes the bytes. The bytes are the same for
/// the same plaintext and key as the 1.0.0 form in `api_1/encryptor.dart.in`.
///
/// The test encryptor's MAC does not cover finality, so `isFinalChunk` is read
/// and ignored.
library;

import 'dart:typed_data';

import 'package:cellar/cellar.dart';

import '../core/test_encryptor.dart';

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
