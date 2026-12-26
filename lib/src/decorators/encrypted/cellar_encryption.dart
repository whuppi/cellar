import 'dart:typed_data';

import 'package:cellar/src/decorators/encrypted/encryption_key_resolver.dart';
import 'package:cellar/src/decorators/encrypted/object_encryptor.dart';
import 'package:cellar/src/decorators/encrypted/sealed/seal_constants.dart';
import 'package:cellar/src/encryption/seal_cipher.dart';
import 'package:cellar/src/encryption/wrapping_keys.dart';
import 'package:meta/meta.dart';

/// The encryption settings of a `Cellar`.
final class CellarEncryption {
  /// Seals objects in [cipher] under the keys of [wrappingKeys].
  ///
  /// Throws [ArgumentError] for a [chunkSize] that is not a power of two
  /// from 4 KiB to 16 MiB, and for two ciphers with one id.
  CellarEncryption({
    required this.cipher,
    required this.wrappingKeys,
    List<SealCipher> alsoReads = const [],
    this.chunkSize = 65536,
    this.encryptorFormat,
  }) : alsoReads = List.unmodifiable(alsoReads),
       chunkExponent = _exponentOf(chunkSize) {
    final ids = <int>{};
    for (final given in [cipher, ...alsoReads]) {
      if (!sealCipherIsAssigned(given.id)) {
        throw ArgumentError.value(
          given.id,
          'cipher.id',
          'is not 1 to 3 or 128 to 255',
        );
      }
      if (!ids.add(given.id)) {
        throw ArgumentError.value(given.id, 'alsoReads', 'two ciphers have it');
      }
    }
  }

  /// The simple case: one cipher and one wrapping key of 32 bytes.
  factory CellarEncryption.withKey(
    SealCipher cipher,
    Uint8List wrappingKeyBytes, {
    String wrappingKeyId = 'default',
    EncryptorFormat? encryptorFormat,
  }) => CellarEncryption(
    cipher: cipher,
    wrappingKeys: WrappingKeys.single(
      WrappingKey(wrappingKeyId, wrappingKeyBytes),
    ),
    encryptorFormat: encryptorFormat,
  );

  /// The cipher that new objects and their wrapped data keys are sealed in.
  final SealCipher cipher;

  /// Where the wrapping key of each object comes from.
  final WrappingKeys wrappingKeys;

  /// Other ciphers this cellar opens: the ciphers of objects written earlier.
  final List<SealCipher> alsoReads;

  /// The plaintext bytes in one chunk of a new object.
  final int chunkSize;

  /// Reads the objects that the application's own encryptor wrote; while it is
  /// given, a person who can change the store can put such an object at any
  /// storage key, and a read hands out whatever that encryptor accepts, in a `required`
  /// bucket too.
  ///
  /// Take it away when no such object is left. Without it, a read of one throws
  /// `UnsupportedEncryptionError`.
  final EncryptorFormat? encryptorFormat;

  /// The exponent of [chunkSize].
  @internal
  final int chunkExponent;

  static int _exponentOf(int chunkSize) {
    var size = 1;
    for (var exponent = 0; exponent <= sealMaxChunkExponent; exponent++) {
      if (size == chunkSize && exponent >= sealMinChunkExponent) {
        return exponent;
      }
      size *= 2;
    }
    throw ArgumentError.value(
      chunkSize,
      'chunkSize',
      'is not a power of two from 4 KiB to 16 MiB',
    );
  }
}

/// The encryptor format: the bytes an application's [ObjectEncryptor] wrote.
///
/// It holds the two classes the application encrypted with. cellar reads the
/// format with them and never writes it.
final class EncryptorFormat {
  /// Reads objects with [encryptor] and the encryption keys of [keyResolver].
  ///
  /// Throws [ArgumentError] for an encryptor whose `headerSize` or
  /// `chunkMacSize` is not above 0.
  EncryptorFormat({required this.encryptor, required this.keyResolver}) {
    for (final (name, size) in [
      ('headerSize', encryptor.headerSize),
      ('chunkMacSize', encryptor.chunkMacSize),
    ]) {
      if (size < 1) {
        throw ArgumentError.value(size, 'encryptor.$name', 'must be above 0');
      }
    }
  }

  /// The application's encryptor; only its decrypting members are called.
  final ObjectEncryptor encryptor;

  /// The application's key resolver.
  final EncryptionKeyResolver keyResolver;
}
