/// Encryption for tests: the settings of a cellar, the layer over a store, and
/// objects of the encryptor format as cellar 1.0.0 stored them.
library;

import 'dart:typed_data';

import 'package:cellar/backend.dart';

import 'fake_encryptor.dart';
import 'test_seal_ciphers.dart';

/// The wrapping key of [testEncryption], under the id `test`.
final WrappingKey testWrappingKey = WrappingKey(
  'test',
  Uint8List.fromList([for (var i = 1; i <= 32; i++) i]),
);

/// The wrapping keys of a test: one key at every place, until the test locks
/// all of them or takes the key of some places away.
final class TestWrappingKeys implements WrappingKeys {
  /// While true no place has a key, as in a locked profile.
  bool locked = false;

  /// Storage keys that have no wrapping key.
  final Set<String> missing = {};

  WrappingKey? _at(ObjectPlace place) =>
      locked || missing.contains(place.key) ? null : testWrappingKey;

  @override
  WrappingKey? current(ObjectPlace place) => _at(place);

  @override
  WrappingKey? withId(String id, ObjectPlace place) =>
      id == testWrappingKey.id ? _at(place) : null;
}

/// The encryption settings of a cellar under test: AES-256-GCM, one wrapping
/// key, and the least chunk size, so a small body has several chunks.
CellarEncryption testEncryption({
  SealCipher? cipher,
  WrappingKeys? wrappingKeys,
  int chunkSize = 4096,
  EncryptorFormat? encryptorFormat,
}) => CellarEncryption(
  cipher: cipher ?? testAes256Gcm,
  wrappingKeys: wrappingKeys ?? WrappingKeys.single(testWrappingKey),
  chunkSize: chunkSize,
  encryptorFormat: encryptorFormat,
);

/// The encryption layer over [inner], as the bucket [bucket]: in a cellar the
/// name must be the one the cellar gives it. It reads plain objects too unless
/// [mode] says otherwise: most tests store both kinds.
EncryptedBackend encryptedOver(
  StorageBackend inner, {
  String bucket = 'test',
  CellarEncryption? encryption,
  EncryptionMode mode = EncryptionMode.byDefault,
  StorageBackend? plaintextStore,
}) => EncryptedBackend(
  inner: inner,
  bucket: bucket,
  encryption: encryption ?? testEncryption(),
  mode: mode,
  plaintextStore: plaintextStore,
);

/// The encryptor format of a test: [encryptor] (a [FakeEncryptor] unless told)
/// under the encryption key [key].
EncryptorFormat testEncryptorFormat({
  ObjectEncryptor? encryptor,
  Object key = 'encryptorFormat',
}) => EncryptorFormat(
  encryptor: encryptor ?? FakeEncryptor(streamChunkSize: 64),
  keyResolver: FixedKeyResolver(key),
);

/// Stores [plain] at [key] of [store] as cellar 1.0.0 stored an encrypted
/// object: the ciphertext of [encryptorFormat] and the bare names. Plant it
/// before the layer opens the store: only a store that held it first is born at
/// format 1, where the bare names count.
Future<void> plantEncryptorFormat(
  StorageBackend store,
  String key,
  Uint8List plain, {
  EncryptorFormat? encryptorFormat,
  Map<String, String> metadata = const {},
  String? contentType,
}) async {
  final reader = encryptorFormat ?? testEncryptorFormat();
  final encryptionKey = await reader.keyResolver.resolveKey(key);
  await store.write(
    key,
    await reader.encryptor.encryptBytes(plain, encryptionKey!),
    WriteOptions(
      contentType: contentType,
      metadata: {
        ...metadata,
        'encrypted': 'true',
        'originalSize': '${plain.length}',
      },
    ),
  );
}
