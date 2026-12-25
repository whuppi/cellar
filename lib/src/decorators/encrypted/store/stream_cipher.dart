import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/decorators/encrypted/cellar_encryption.dart';
import 'package:cellar/src/decorators/encrypted/object_encryptor.dart';
import 'package:cellar/src/decorators/encrypted/store/seen_info.dart'
    show cutToHeader;

/// Decrypts, as streams, the bodies the older format encrypted.
final class StreamCipher {
  /// Reads with the encryptor and the key resolver the application kept.
  StreamCipher(this._legacy);
  final LegacyEncryption _legacy;

  ObjectEncryptor get _encryptor => _legacy.encryptor;

  String _overLargestChunk(int chunkSize) =>
      'the header names a chunk size of $chunkSize bytes, above the largest '
      'one, ObjectEncryptor.maxChunkSize (${ObjectEncryptor.maxChunkSize})';

  /// Decrypts the inner object's [source], which is read once.
  ///
  /// Without [recorded], the first [ObjectEncryptor.headerSize] bytes say what
  /// the object is: an object that does not start with the encryption header,
  /// or that ends before it, is plaintext and passes through as it comes.
  /// Otherwise the
  /// rest is cut into pieces of one chunk and its MAC, with one piece of
  /// look-ahead: a piece is the final chunk when the stream ends after it.
  /// An object with no bytes after its header is one that was cut, and fails
  /// with [CorruptedObjectError]; with [namesEmpty] its metadata names a
  /// plaintext of no bytes, and it yields nothing.
  ///
  /// With [recorded], the object's record says it is encrypted: the bytes
  /// must start with the header, or the read is [CorruptedObjectError].
  Stream<List<int>> decrypting(
    String key,
    Stream<List<int>> source, {
    bool recorded = false,
    bool namesEmpty = false,
  }) async* {
    final iterator = StreamIterator<List<int>>(source);
    try {
      var buffer = Uint8List(0);
      var ended = false;
      Future<void> more() async {
        if (await iterator.moveNext()) {
          buffer = _joined(buffer, iterator.current);
        } else {
          ended = true;
        }
      }

      final headerSize = _encryptor.headerSize;
      while (buffer.length < headerSize && !ended) {
        await more();
      }
      if (buffer.length < headerSize || !_encryptor.isEncrypted(buffer)) {
        if (recorded) {
          throw CorruptedObjectError(
            key,
            cause: 'the record says encrypted, and the bytes have no header',
          );
        }
        if (buffer.isNotEmpty) yield buffer;
        while (!ended && await iterator.moveNext()) {
          yield iterator.current;
        }
        return;
      }

      final encKey = await _legacy.keyResolver.resolveKey(key);
      if (encKey == null) throw EncryptionKeyMissingError(key);
      final header = _encryptor.parseHeader(
        Uint8List.sublistView(buffer, 0, headerSize),
      );
      if (header.chunkSize <= 0) {
        throw InvalidHeaderError(key, cause: 'the chunk size is zero');
      }
      if (header.chunkSize > ObjectEncryptor.maxChunkSize) {
        throw CorruptedObjectError(
          key,
          cause: _overLargestChunk(header.chunkSize),
        );
      }
      final unit = header.chunkSize + _encryptor.chunkMacSize;
      // An object of an earlier version may have a longer header than the
      // encryptor names; its own size says where the first chunk begins.
      while (buffer.length < header.headerSize && !ended) {
        await more();
      }
      buffer = Uint8List.sublistView(
        buffer,
        buffer.length < header.headerSize ? buffer.length : header.headerSize,
      );
      for (var index = 0; ; index++) {
        while (buffer.length <= unit && !ended) {
          await more();
        }
        if (buffer.isEmpty) {
          if (namesEmpty) return;
          throw CorruptedObjectError(key, cause: cutToHeader);
        }
        final isFinal = buffer.length <= unit;
        final piece = Uint8List.sublistView(
          buffer,
          0,
          isFinal ? buffer.length : unit,
        );
        buffer = Uint8List.sublistView(buffer, piece.length);
        final plain = await _encryptor.decryptChunk(
          piece,
          encKey,
          header.nonce,
          index,
          isFinalChunk: isFinal,
        );
        if (plain.isNotEmpty) yield plain;
        if (isFinal) return;
      }
    } finally {
      await iterator.cancel();
    }
  }

  Uint8List _joined(Uint8List head, List<int> next) {
    // A copy: the store may fill its buffer again for the next chunk.
    return Uint8List(head.length + next.length)
      ..setAll(0, head)
      ..setAll(head.length, next);
  }
}
