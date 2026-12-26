import 'dart:typed_data';

/// The fields of an encrypted object's header, as [ObjectEncryptor.parseHeader]
/// reads them.
final class EncryptionHeader {
  /// The header's fields, as the encryptor read them.
  const EncryptionHeader({
    required this.chunkSize,
    required this.originalSize,
    required this.nonce,
    required this.headerSize,
    required this.chunkCount,
  });

  /// The plaintext chunk size of the stream.
  final int chunkSize;

  /// The plaintext size, 0 while a streamed object's header is provisional.
  final int originalSize;

  /// The bytes that [ObjectEncryptor.decryptChunk] gets as its `nonce`, as
  /// [ObjectEncryptor.parseHeader] answered them. cellar never reads or changes
  /// them. An encryptor returns the whole header here, so that `decryptChunk`
  /// can check the header with each chunk's MAC.
  final Uint8List nonce;

  /// The size of the header in bytes: [ObjectEncryptor.headerSize], for every
  /// object.
  final int headerSize;

  /// The number of chunks, 0 while a streamed object's header is provisional.
  final int chunkCount;
}

/// Reads objects that an earlier release of your app encrypted: the encryptor of
/// a `LegacyEncryption`.
///
/// Do not write a new one. cellar has its own format for the objects it
/// encrypts, in the cipher of a `CipherSuite`, and it never calls [encryptStream],
/// [encryptBytes] or [decryptStream]. The migration guide says how an old
/// encryptor is kept.
///
/// The format it reads is a header and then chunks, each with a MAC of its own:
///
/// ```
/// [header][chunk0 + mac][chunk1 + mac]...[final chunk + mac]
/// ```
///
/// What a read of such an object promises is what these MACs cover. When a MAC
/// leaves out the place of its chunk, the header, or the mark of the last chunk,
/// a person who can change the store can change that part unseen.
///
/// No 2.x release adds a member or a parameter here. A new ability is a new
/// capability, or a second interface that extends this one.
//
// DESIGN NOTE — interface, not implementation.
//
// Cellar declares what it needs from an object encryptor and nothing more.
// The `key` parameter is `Object` on purpose: cellar doesn't care
// whether your key is a SecretKey, raw bytes, a handle from a hardware
// keystore, or anything else. Whoever implements ObjectEncryptor knows.
abstract interface class ObjectEncryptor {
  /// Default encryption chunk size — 256 KiB. Balances per-chunk MAC
  /// overhead against memory per chunk in flight.
  static const int defaultChunkSize = 256 * 1024;

  /// The largest chunk size a header may name: 64 MiB. A read holds one chunk in
  /// memory, so a header that was damaged could otherwise ask for a whole object
  /// at once. A read of an object with a larger one throws a
  /// `CorruptedObjectError`.
  static const int maxChunkSize = 64 * 1024 * 1024;

  /// Size of the file header in bytes, greater than 0, and the same for every
  /// object: each [EncryptionHeader.headerSize] equals it.
  int get headerSize;

  /// Size of per-chunk MAC in bytes (appended after each encrypted chunk),
  /// greater than 0.
  int get chunkMacSize;

  /// Encrypts a stream. cellar never calls it: it is here because the encryptors
  /// of earlier releases have it.
  Stream<List<int>> encryptStream(
    Stream<List<int>> plaintext,
    Object key, {
    int chunkSize = ObjectEncryptor.defaultChunkSize,
  });

  /// Encrypts bytes in memory. cellar never calls it, as [encryptStream].
  Future<Uint8List> encryptBytes(
    Uint8List plaintext,
    Object key, {
    int chunkSize = ObjectEncryptor.defaultChunkSize,
  });

  /// True streaming decrypt.
  ///
  /// Takes the raw ciphertext stream (header + encrypted chunks with MACs),
  /// yields plaintext chunks. Each chunk's MAC is verified before yielding.
  ///
  /// Throws the errors of [decryptChunk] and [parseHeader].
  Stream<List<int>> decryptStream(Stream<List<int>> ciphertext, Object key);

  /// Decrypt a single chunk and verify its MAC.
  ///
  /// [chunkWithMac] contains the encrypted data followed by the MAC.
  /// [nonce] is what [parseHeader] answered as [EncryptionHeader.nonce], byte
  /// for byte.
  /// [chunkIndex] is the 0-based chunk position (for counter derivation).
  /// [isFinalChunk] says whether this is the file's last chunk. The
  /// implementation must authenticate that the chunk is or is not the last: a
  /// ciphertext cut at a chunk edge, or cut to its header, must fail.
  ///
  /// Throws a `ChunkVerificationError` that names [chunkIndex] when the MAC does
  /// not verify, and for a chunk shorter than its MAC. cellar knows that type: a
  /// range read that meets it looks whether the object was replaced meanwhile,
  /// and then reads the new one. Any other error reaches the caller of the read
  /// as it is. An application may log what a read throws, so an error holds no
  /// encryption key and no plaintext.
  Future<Uint8List> decryptChunk(
    Uint8List chunkWithMac,
    Object key,
    Uint8List nonce,
    int chunkIndex, {
    required bool isFinalChunk,
  });

  /// Decrypt an entire file from bytes. Convenience wrapper.
  ///
  /// Reads header, decrypts all chunks, verifies all MACs, returns plaintext.
  /// For large files, use [decryptStream] instead.
  ///
  /// Throws the errors of [decryptChunk] and [parseHeader].
  Future<Uint8List> decryptBytes(Uint8List ciphertext, Object key);

  /// Parse the file header.
  ///
  /// Returns all fields needed for random-access chunk decryption. Bytes that
  /// are no header of this encryptor throw an `InvalidHeaderError`: a listing
  /// then keeps the object with no information, and any other error ends it.
  ///
  /// Streaming-write contract: `chunkSize` and `nonce` MUST be final the
  /// moment the header is emitted at stream start — only `originalSize`
  /// and `chunkCount` may be provisional (0) until the stream ends.
  /// `EncryptedBackend` reads the header's `chunkSize` before the stored
  /// object is committed and keeps it in the object's metadata, and derives
  /// a streamed object's plaintext size from the ciphertext length and that
  /// chunk size; a chunk size that changed mid-stream would make the size
  /// (and random access) wrong. The header is the first `headerSize` bytes
  /// of the encrypted stream, in any number of events: `EncryptedBackend`
  /// takes them before it starts the inner write.
  EncryptionHeader parseHeader(Uint8List headerBytes);

  /// Check if bytes start with the encryption magic header.
  bool isEncrypted(Uint8List bytes);
}
