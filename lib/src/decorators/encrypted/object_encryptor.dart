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

/// Bring-your-own encryption interface for `EncryptedBackend`.
///
/// Cellar ships no encryption implementation — encryption is fully
/// optional. If you want it, implement this interface over the crypto
/// library of your choice (AES, libsodium, a Flutter crypto plugin, etc.)
/// and pass the implementation in via
/// `CellarEncryption`.
///
/// This interface is the STREAM construction: a header with a nonce, then
/// chunks with a counter and a MAC each.
///
/// `ObjectEncryptorConformance` in `package:cellar/testing.dart` checks an
/// implementation against this contract. Run it before the encryptor meets a
/// store.
///
/// ## File format the implementation must produce
///
/// ```
/// [header][chunk0 + mac][chunk1 + mac]...[final chunk + mac]
/// ```
///
/// The MAC of every chunk authenticates the chunk's bytes, its place, whether it
/// is the last one, and the encryption key. A chunk that was changed, moved or
/// taken from another object is refused, and so is another encryption key.
///
/// The MAC of every chunk also authenticates the whole header: when one byte of the
/// header was changed, the first chunk that is decrypted fails. cellar reads
/// the chunk size and the plaintext size from the header, so a header that is
/// not authenticated lets a person choose which bytes a range read returns.
///
/// Each chunk carries its own MAC. That's what makes the rest work:
/// - **Streaming encrypt**: emit one chunk at a time; never buffer more.
/// - **Streaming decrypt**: read and verify one chunk at a time.
/// - **Chunk-aware range reads**: decrypt only the chunks overlapping
///   the requested byte range.
/// - **Early corruption detection**: a bad chunk surfaces at read time,
///   not after the whole file has been loaded.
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
  /// at once. `EncryptedBackend` refuses to store an object with a larger one,
  /// and a read of one throws a `CorruptedObjectError`.
  static const int maxChunkSize = 64 * 1024 * 1024;

  /// Size of the file header in bytes, greater than 0, and the same for every
  /// object: each [EncryptionHeader.headerSize] equals it. `EncryptedBackend`
  /// refuses to store an object whose header names another size.
  int get headerSize;

  /// Size of per-chunk MAC in bytes (appended after each encrypted chunk),
  /// greater than 0.
  int get chunkMacSize;

  /// True streaming encrypt.
  ///
  /// Yields: `[header bytes]`, `[chunk0 + mac]`, `[chunk1 + mac]`, ...
  ///
  /// Never buffers more than one chunk in memory. Safe for arbitrarily
  /// large files (7GB model files, FLAC audio, video).
  ///
  /// An empty plaintext is encrypted to a header and one final chunk that holds
  /// only its MAC. A ciphertext is never a header alone: `EncryptedBackend`
  /// refuses to store one.
  ///
  /// Each call draws a new nonce from a secure random source and writes it into
  /// the header. So two encryptions of the same bytes with the same encryption
  /// key give different headers and different chunks. With most ciphers a nonce
  /// that is used twice shows the plaintext.
  ///
  /// [chunkSize] is the plaintext chunk size in bytes (default 256KB) that
  /// `EncryptedBackend` asks for. An implementation may choose its own: the
  /// chunk size stored with a streamed object is the one the emitted header
  /// carries, not this one.
  Stream<List<int>> encryptStream(
    Stream<List<int>> plaintext,
    Object key, {
    int chunkSize = ObjectEncryptor.defaultChunkSize,
  });

  /// Encrypt a byte buffer. Convenience wrapper for small files.
  ///
  /// Internally wraps [plaintext] as a single-element stream and collects
  /// the result. For large files, use [encryptStream] directly.
  ///
  /// An empty plaintext is encrypted to a header and one final chunk that holds
  /// only its MAC, and each call draws a new nonce, as in [encryptStream].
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
