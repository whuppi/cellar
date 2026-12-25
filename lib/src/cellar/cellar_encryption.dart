import 'package:cellar/src/decorators/encrypted/encryption_key_resolver.dart';
import 'package:cellar/src/decorators/encrypted/object_encryptor.dart';

/// Encryption configuration for a `Cellar`.
///
/// Pass an [encryptor] (your [ObjectEncryptor] implementation) and a
/// [keyResolver], which gives the encryption key of each object. Without a
/// resolver no object can be encrypted or decrypted. [encryptByDefault] is the
/// fallback policy when a write's `encrypt:` parameter is null.
final class CellarEncryption {
  /// Bundle the BYO-crypto pieces; [encryptByDefault] sets the policy
  /// for writes that don't pass an explicit `encrypt:` option.
  const CellarEncryption({
    required this.encryptor,
    this.keyResolver,
    this.encryptByDefault = true,
  });

  /// The encryption algorithm. Bring your own (e.g. AES via
  /// libsodium, WebCrypto, …) or implement [ObjectEncryptor]
  /// over any other library.
  final ObjectEncryptor encryptor;

  /// Looks up the encryption key of an object by its storage key. With one key
  /// for everything, give a resolver that always answers that key: when no key
  /// is found, or the resolver is null, an encrypted write and a read of an
  /// encrypted object throw an `EncryptionKeyMissingError`.
  final EncryptionKeyResolver? keyResolver;

  /// Default encryption decision when a write's `encrypt:` is null.
  /// `true` (default) means "encrypt unless the caller asks for plaintext".
  /// Set `false` for opt-in encryption.
  final bool encryptByDefault;
}
