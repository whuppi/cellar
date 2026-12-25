import 'dart:async';
import 'dart:typed_data';

/// An AEAD cipher with a 256-bit key and a 16-byte tag, as cellar calls one.
///
/// An implementation keeps no state between calls and may be called for
/// several chunks at once.
abstract interface class CipherSuite {
  /// The number stored in every object and grant this suite seals: 1, 2 or 3
  /// for the suites cellar names, 128 to 255 for a suite of your own.
  int get id;

  /// The length of the cipher's nonce in bytes: 12 or 24.
  int get nonceLength;

  /// Prepares the 32 bytes of [keyBytes] for [seal] and [open].
  ///
  /// Copies the bytes: the caller may overwrite [keyBytes] as soon as this
  /// call has completed, and the key must go on working.
  FutureOr<SuiteKey> importKey(Uint8List keyBytes);

  /// Encrypts [plaintext] and answers the ciphertext followed by the 16-byte
  /// tag, in a new list.
  FutureOr<Uint8List> seal(
    SuiteKey suiteKey,
    Uint8List nonce,
    Uint8List plaintext,
    Uint8List associatedData,
  );

  /// Decrypts what [seal] answered, or throws [SealAuthenticationError] when
  /// the tag does not verify.
  FutureOr<Uint8List> open(
    SuiteKey suiteKey,
    Uint8List nonce,
    Uint8List sealed,
    Uint8List associatedData,
  );
}

/// A key a [CipherSuite] has prepared; cellar never looks inside.
abstract interface class SuiteKey {
  /// Frees what the key holds; a second call frees nothing more.
  void dispose();
}

/// Thrown by [CipherSuite.open] when the tag does not verify.
final class SealAuthenticationError implements Exception {
  /// A failed tag carries no detail.
  const SealAuthenticationError();
}
