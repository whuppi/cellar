import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/cellar.dart';

import 'fake_encryptor.dart';

/// How [ReshapingEncryptor] delivers the encrypted stream.
enum EncryptedStreamShape {
  /// The header in three events, then the rest as the fake emits it.
  headerSplit,

  /// The header and the first chunk in one event.
  headerWithData,

  /// A stream that ends inside the header.
  endsInHeader,

  /// A header emitted only after the first event of the plaintext is read.
  headerAfterFirstPlaintext,

  /// A header of zero bytes, which [FakeEncryptor.parseHeader] refuses.
  corruptHeader,
}

/// A [ObjectEncryptor] over [FakeEncryptor] that changes how the encrypted
/// stream is cut into events, or what the header says, and nothing else.
class ReshapingEncryptor implements ObjectEncryptor {
  ReshapingEncryptor({
    this.shape,
    this.reportsZeroChunkSize = false,
    int streamChunkSize = 64,
  }) : _fake = FakeEncryptor(streamChunkSize: streamChunkSize);

  /// How the stream is cut, or null to leave it as the fake emits it.
  final EncryptedStreamShape? shape;

  /// Whether [parseHeader] reports a chunk size of zero.
  final bool reportsZeroChunkSize;

  final FakeEncryptor _fake;

  /// Whether the latest stream from [encryptStream] has ended or was
  /// cancelled.
  bool streamClosed = false;

  @override
  int get headerSize => _fake.headerSize;

  @override
  int get chunkMacSize => _fake.chunkMacSize;

  @override
  Stream<List<int>> encryptStream(
    Stream<List<int>> plaintext,
    Object key, {
    int chunkSize = ObjectEncryptor.defaultChunkSize,
  }) async* {
    if (shape == EncryptedStreamShape.headerAfterFirstPlaintext) {
      final iterator = StreamIterator<List<int>>(plaintext);
      final first = await iterator.moveNext();
      Stream<List<int>> replay() async* {
        if (!first) return;
        yield iterator.current;
        while (await iterator.moveNext()) {
          yield iterator.current;
        }
      }

      try {
        yield* _fake.encryptStream(replay(), key, chunkSize: chunkSize);
      } finally {
        await iterator.cancel();
        streamClosed = true;
      }
      return;
    }
    var index = 0;
    Uint8List? header;
    try {
      await for (final event in _fake.encryptStream(
        plaintext,
        key,
        chunkSize: chunkSize,
      )) {
        final bytes = Uint8List.fromList(event);
        switch (shape) {
          case EncryptedStreamShape.headerSplit when index == 0:
            yield bytes.sublist(0, 10);
            yield bytes.sublist(10, 20);
            yield bytes.sublist(20);
          case EncryptedStreamShape.headerWithData when index == 0:
            header = bytes;
          case EncryptedStreamShape.headerWithData when header != null:
            yield (BytesBuilder(copy: false)
                  ..add(header)
                  ..add(bytes))
                .takeBytes();
            header = null;
          case EncryptedStreamShape.corruptHeader when index == 0:
            yield Uint8List(headerSize);
          case EncryptedStreamShape.endsInHeader:
            yield bytes.sublist(0, 10);
            return;
          default:
            yield bytes;
        }
        index++;
      }
      if (header != null) yield header;
    } finally {
      streamClosed = true;
    }
  }

  @override
  Future<Uint8List> encryptBytes(
    Uint8List plaintext,
    Object key, {
    int chunkSize = ObjectEncryptor.defaultChunkSize,
  }) => _fake.encryptBytes(plaintext, key, chunkSize: chunkSize);

  @override
  Stream<List<int>> decryptStream(Stream<List<int>> ciphertext, Object key) =>
      _fake.decryptStream(ciphertext, key);

  @override
  Future<Uint8List> decryptChunk(
    Uint8List chunkWithMac,
    Object key,
    Uint8List nonce,
    int chunkIndex, {
    required bool isFinalChunk,
  }) => _fake.decryptChunk(
    chunkWithMac,
    key,
    nonce,
    chunkIndex,
    isFinalChunk: isFinalChunk,
  );

  @override
  Future<Uint8List> decryptBytes(Uint8List ciphertext, Object key) =>
      _fake.decryptBytes(ciphertext, key);

  @override
  ({
    int chunkSize,
    int originalSize,
    Uint8List nonce,
    int headerSize,
    int chunkCount,
  })
  parseHeader(Uint8List headerBytes) {
    final header = _fake.parseHeader(headerBytes);
    if (!reportsZeroChunkSize) return header;
    return (
      chunkSize: 0,
      originalSize: header.originalSize,
      nonce: header.nonce,
      headerSize: header.headerSize,
      chunkCount: header.chunkCount,
    );
  }

  @override
  bool isEncrypted(Uint8List bytes) => _fake.isEncrypted(bytes);
}
