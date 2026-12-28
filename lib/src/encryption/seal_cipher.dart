import 'dart:async';
import 'dart:typed_data';

/// An AEAD cipher with a 256-bit key and a 16-byte tag, as cellar calls one.
///
/// An implementation keeps no state between calls and may be called for
/// several chunks at once. It neither keeps nor changes a list it is given: a
/// key, a nonce, associated data or an input. The caller uses each again once
/// the call has completed.
///
/// cellar pauses between two chunks, never inside one: a call that answers at
/// once holds the isolate for as long as it computes.
///
/// No 2.x release adds a member or a parameter here. A new ability is a new
/// capability, or a second interface that extends this one.
abstract interface class SealCipher {
  /// The number stored with every object and every wrapped data key this cipher
  /// seals: 1, 2 or 3 for the ciphers cellar names, 128 to 255 for a cipher of
  /// your own.
  int get id;

  /// The length of the cipher's nonce in bytes: 12 or 24.
  int get nonceLength;

  /// Prepares the 32 bytes of [keyBytes] for [seal] and [open].
  ///
  /// Copies the bytes: the caller may overwrite [keyBytes] as soon as this
  /// call has completed, and the key must go on working. Throws an
  /// [ArgumentError] when [keyBytes] is not 32 bytes.
  FutureOr<CipherKey> importKey(Uint8List keyBytes);

  /// Encrypts [plaintext] and answers the ciphertext followed by the 16-byte
  /// tag, in a new list. Throws an [ArgumentError] when [nonce] is not
  /// [nonceLength] bytes.
  FutureOr<Uint8List> seal(
    CipherKey cipherKey,
    Uint8List nonce,
    Uint8List plaintext,
    Uint8List associatedData,
  );

  /// Decrypts what [seal] answered, in a new list that shares no memory with
  /// [sealed], or throws [SealAuthenticationError] when the tag does not verify
  /// or [sealed] is shorter than 16 bytes. Throws an [ArgumentError] when [nonce] is not
  /// [nonceLength] bytes.
  FutureOr<Uint8List> open(
    CipherKey cipherKey,
    Uint8List nonce,
    Uint8List sealed,
    Uint8List associatedData,
  );
}

/// A key a [SealCipher] has prepared; cellar never looks inside.
///
/// No 2.x release adds a member or a parameter here. A new ability is a new
/// capability, or a second interface that extends this one.
abstract interface class CipherKey {
  /// Frees what the key holds; a second call frees nothing more.
  void dispose();
}

/// Thrown by [SealCipher.open] when the tag does not verify. cellar catches it;
/// an application never sees it.
final class SealAuthenticationError implements Exception {
  /// A failed tag carries no detail.
  const SealAuthenticationError();
}
