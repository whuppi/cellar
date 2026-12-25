import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/contract/storage_backend.dart';
import 'package:cellar/src/contract/write_options.dart';
import 'package:cellar/src/decorators/encrypted/encryption_key_resolver.dart';
import 'package:cellar/src/decorators/encrypted/object_encryptor.dart';
import 'package:cellar/src/decorators/encrypted/store/seen_info.dart';
import 'package:cellar/src/foundation/callbacks.dart';
import 'package:cellar/src/rules/reserved_metadata.dart';

/// Encrypts and decrypts bodies as streams.
final class StreamCipher {
  /// Made once by the backend, after the parts it works with.
  StreamCipher({
    required this._seen,
    required this._encryptor,
    required this._inner,
    required this._keyResolver,
  });
  final SeenInfo _seen;
  final ObjectEncryptor _encryptor;
  final StorageBackend _inner;
  final EncryptionKeyResolver? _keyResolver;

  /// The encrypted streamed write of [key]: one commit of the inner backend,
  /// when the stream ends. It needs no hold on [key].
  Future<void> write(
    String key,
    Stream<List<int>> byteStream,
    WriteOptions options,
  ) async {
    final encKey = await resolveKey(key, options);

    // True streaming encrypt — per-chunk MACs, never buffers whole file.
    // Progress is reported here, in plaintext space — the inner backend
    // only sees ciphertext counts (header + MAC overhead), which would
    // skew a progress bar sized to the source.
    var plainBytes = 0;
    final countingStream = byteStream.map((chunk) {
      plainBytes += chunk.length;
      tell(() => options.onProgress?.call(plainBytes, null));
      return chunk;
    });

    final encrypted = StreamIterator<List<int>>(
      _encryptor.encryptStream(
        countingStream,
        encKey,
        chunkSize: ObjectEncryptor.defaultChunkSize,
      ),
    );
    try {
      // The plaintext size is not known until the stream ends, but it
      // follows from the stored length and the chunk size, which is final
      // when the header is emitted. Taking the header first puts that chunk
      // size into the metadata of the one commit. It is the header's, not
      // the size asked for: an encryptor may choose its own.
      final first = await _takeHeader(key, encrypted);
      final chunkSize = headerToStore(key, first).chunkSize;
      // onProgress is deliberately absent: the counting stream above
      // already reports it in plaintext space.
      WriteError? unframed;
      try {
        await _inner.writeStream(
          key,
          _replayed(
            first,
            encrypted,
            // Before the store commits, so nothing is stored.
            atEnd: (bytes) {
              try {
                refuseUnframed(key, bytes);
              } on WriteError catch (error, stack) {
                unframed = error;
                Error.throwWithStackTrace(error, stack);
              }
            },
          ),
          WriteOptions(
            contentType: options.contentType,
            metadata: {
              ...options.metadata,
              ..._seen.ownNames({
                metaEncrypted: 'true',
                if (chunkSize > 0)
                  metaEncryptionChunkSize: chunkSize.toString(),
              }),
            },
            ifAbsent: options.ifAbsent,
            ifMatch: options.ifMatch,
            agedFrom: options.agedFrom,
          ),
        );
      } on Object catch (error, stack) {
        // A store may report what the stream threw as an error of its own.
        Error.throwWithStackTrace(unframed ?? error, stack);
      }
    } finally {
      // However the inner write ended, the encrypted stream, and through it
      // the caller's, is not left open.
      await encrypted.cancel();
    }
  }

  /// Refuses a ciphertext of [length] bytes that holds no whole final chunk: the
  /// encryptor broke its contract, and the object would read as one that was
  /// cut.
  void refuseUnframed(String key, int length) {
    if (length >= _encryptor.headerSize + _encryptor.chunkMacSize) return;
    throw WriteError(
      key,
      cause:
          'the encryptor made a ciphertext of $length bytes with no final '
          'chunk: an empty plaintext is encrypted to a header and one final '
          'chunk that holds only its MAC (ObjectEncryptor.encryptStream)',
    );
  }

  /// The header at the start of [cipher], which is about to be stored. A header
  /// that the encryptor itself refuses, or that names another size than the
  /// encryptor or too large a chunk, fails the write.
  EncryptionHeader headerToStore(String key, Uint8List cipher) {
    final EncryptionHeader header;
    try {
      header = _encryptor.parseHeader(
        Uint8List.sublistView(cipher, 0, _encryptor.headerSize),
      );
    } on Object catch (error, stack) {
      Error.throwWithStackTrace(WriteError(key, cause: error), stack);
    }
    if (header.headerSize != _encryptor.headerSize) {
      throw WriteError(
        key,
        cause:
            'the header names a headerSize of ${header.headerSize}, and the '
            'encryptor one of ${_encryptor.headerSize}: every header has the '
            'size ObjectEncryptor.headerSize',
      );
    }
    if (header.chunkSize > ObjectEncryptor.maxChunkSize) {
      throw WriteError(key, cause: _overLargestChunk(header.chunkSize));
    }
    return header;
  }

  String _overLargestChunk(int chunkSize) =>
      'the header names a chunk size of $chunkSize bytes, above the largest '
      'one, ObjectEncryptor.maxChunkSize (${ObjectEncryptor.maxChunkSize})';

  /// The bytes of [encrypted] up to and including its header, which may come
  /// in any number of events and together with data.
  Future<Uint8List> _takeHeader(
    String key,
    StreamIterator<List<int>> encrypted,
  ) async {
    var taken = Uint8List(0);
    while (taken.length < _encryptor.headerSize) {
      if (!await encrypted.moveNext()) {
        throw WriteError(
          key,
          cause: "the encryptor's stream ended before its header",
        );
      }
      taken = _joined(taken, encrypted.current);
    }
    return taken;
  }

  /// [first], then the rest of [rest]; [rest] is cancelled when the listener
  /// stops. [atEnd] gets the count of all bytes after the last one, and what it
  /// throws ends the stream.
  Stream<List<int>> _replayed(
    Uint8List first,
    StreamIterator<List<int>> rest, {
    required void Function(int bytes) atEnd,
  }) async* {
    try {
      yield first;
      var bytes = first.length;
      while (await rest.moveNext()) {
        bytes += rest.current.length;
        yield rest.current;
      }
      atEnd(bytes);
    } finally {
      await rest.cancel();
    }
  }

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

      final encKey = await _keyResolver?.resolveKey(key);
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

  /// The encryption key of [key]: the one of the write's options, else the
  /// resolver's.
  Future<Object> resolveKey(String key, WriteOptions options) async {
    final encKey = options.encryptionKey ?? await _keyResolver?.resolveKey(key);
    if (encKey == null) {
      throw EncryptionKeyMissingError(key);
    }
    return encKey;
  }
}
