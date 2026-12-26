/// Cross-platform object storage in pure Dart: no Flutter SDK, no plugins.
///
/// Construct a `Cellar`, open it, use it. The same API works on every
/// platform, and the caller never asks which one it runs on: a store keeps
/// bytes where the caller's roots say it may. A consumer that needs a path
/// or a URI asks for a handle with `materialize`. Flutter apps use
/// `cellar_flutter`, which finds the folders.
///
/// ```dart
/// import 'package:cellar/cellar.dart';
///
/// final cellar = Cellar(
///   name: 'my_app',
///   roots: StorageRoots(
///     persistent: '/var/lib/my_app',
///     purgeable: '/var/cache/my_app',
///   ),
/// );
/// await cellar.open();
///
/// await cellar.write('photos/sunset', bytes);
/// final stream = cellar.readStream('photos/sunset');
///
/// // Need a path or a URI to hand to non-Dart code? Materialize it.
/// final handle = await cellar.materialize('photos/sunset');
/// switch (handle) {
///   case MaterializedFile(:final path): // a file path
///     print(path);
///   case MaterializedUri(:final uri): // a URI
///     print(uri);
/// }
/// await handle.dispose();
///
/// await cellar.dispose();
/// ```
///
/// ## Multi-bucket + lifecycle
///
/// ```dart
/// final cellar = Cellar(
///   name: 'my_app',
///   roots: myRoots,
///   buckets: {
///     'main': BucketConfig(),
///     'image_cache': BucketConfig(
///       lifecycle: Lifecycle.cache(maxBytes: 100 * 1024 * 1024),
///     ),
///     'previews': BucketConfig(
///       lifecycle: Lifecycle.scratch(),
///     ),
///   },
///   defaultBucket: 'main',
///   keyPrefix: 'user/ada',
///   encryption: CellarEncryption.withKey(mySuite, wrappingKeyBytes),
/// );
/// await cellar.open();
///
/// await cellar.write('thumb/x', smallBytes, bucket: 'image_cache');
/// ```
///
/// ## Custom backend stacks
///
/// `import 'package:cellar/backend.dart';` exposes the raw
/// backends and decorators (`FileSystemBackend`, `EncryptedBackend`,
/// `PartStoreBackend`, `StorageScope`). Compose your own stack and pass
/// it to `Cellar.withBackends`, including a folder of your own: a
/// `FileSystemBackend` per bucket, an `EncryptedBackend` with a
/// `plaintextStore` where the bucket is encrypted.
library;

// ── The class ──────────────────────────────────────────────────────
export 'src/cellar/cellar.dart' show Cellar;
export 'src/cellar/cellar_change.dart'
    show CellarChange, KeyChanged, PrefixChanged;
export 'src/decorators/encrypted/cellar_encryption.dart'
    show CellarEncryption, LegacyEncryption;
export 'src/cellar/lifecycle/lifecycle.dart'
    show EvictionOrder, EvictionReason, Lifecycle;
export 'src/cellar/lifecycle/eviction.dart' show Eviction;
export 'src/cellar/lifecycle/lifecycle_failure.dart' show LifecycleFailure;
export 'src/cellar/storage_roots.dart';
export 'src/cellar/bucket_config.dart' show BucketConfig, defaultBucketName;

// ── Result + handle types you'll touch in regular use ───────────────
export 'src/contract/object_info.dart' show ObjectInfo;
export 'src/contract/object_seal.dart' show ObjectSeal;
export 'src/contract/capabilities/object_verifier.dart' show VerifyOutcome;
export 'src/contract/list_page.dart' show ListPage, ObjectEntry;
export 'src/contract/materialized_object.dart'
    show MaterializedFile, MaterializedObject, MaterializedUri;
export 'src/contract/volume.dart'
    show
        Volume,
        VolumeDirectory,
        VolumeIndexedDb,
        VolumeOpfsDirectory,
        VolumeForm;
export 'src/cellar/volumes.dart' show Volumes;
export 'src/contract/durability.dart' show Durability;
export 'src/contract/capabilities/storage_persistence.dart'
    show StoragePersistence;
export 'src/contract/store_access.dart' show StoreAccess;
export 'src/contract/storage_notice.dart' show StorageNotice;

// ── Bring-your-own interfaces (encryption is optional) ──────────────
export 'src/decorators/encrypted/object_encryptor.dart'
    show EncryptionHeader, ObjectEncryptor;
export 'src/decorators/encrypted/encryption_key_resolver.dart'
    show EncryptionKeyResolver;
export 'src/encryption/cipher_suite.dart'
    show CipherSuite, SealAuthenticationError, SuiteKey;
export 'src/encryption/encryption_mode.dart' show EncryptionMode;
export 'src/encryption/wrapping_keys.dart'
    show ObjectPlace, WrappingKey, WrappingKeys;

// ── Errors — typed, abstract; a switch over StorageError needs a default ──
export 'src/contract/errors.dart';

// ── Helpers apps may want ───────────────────────────────────────────
export 'src/rules/key_validation.dart' show validateKey, validatePrefix;
export 'src/rules/metadata_validation.dart' show validateMetadata;
