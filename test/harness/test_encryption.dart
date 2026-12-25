/// Encryption for tests: the settings of a cellar, the layer over a store, and
/// objects of the older format as the release before this one stored them.
library;

import 'dart:typed_data';

import 'package:cellar/backend.dart';

import 'fake_encryptor.dart';
import 'test_cipher_suites.dart';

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
  CipherSuite? suite,
  WrappingKeys? wrappingKeys,
  int chunkSize = 4096,
  LegacyEncryption? legacy,
}) => CellarEncryption(
  suite: suite ?? testAes256Gcm,
  wrappingKeys: wrappingKeys ?? WrappingKeys.single(testWrappingKey),
  chunkSize: chunkSize,
  legacy: legacy,
);

/// The encryption layer over [inner], as the bucket [bucket]. It reads plain
/// objects too unless [mode] says otherwise: most tests store both kinds. A
/// layer that goes into a cellar is built for the name its bucket has there;
/// the cellar refuses any other.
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

/// The reader of the older format: [encryptor] (a [FakeEncryptor] unless told)
/// under the encryption key [key].
LegacyEncryption testLegacy({
  ObjectEncryptor? encryptor,
  Object key = 'legacy',
}) => LegacyEncryption(
  encryptor: encryptor ?? FakeEncryptor(streamChunkSize: 64),
  keyResolver: FixedKeyResolver(key),
);

/// Stores [plain] at [key] of [store] as the older release stored an encrypted
/// object: the ciphertext of [legacy] and the bare names. Plant it before the
/// layer opens the store: only a store that held it first is born at the older
/// format, where the bare names count.
Future<void> plantLegacy(
  StorageBackend store,
  String key,
  Uint8List plain, {
  LegacyEncryption? legacy,
  Map<String, String> metadata = const {},
  String? contentType,
}) async {
  final reader = legacy ?? testLegacy();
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
