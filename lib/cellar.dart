/// Cross-platform object storage in pure Dart: no Flutter SDK, no plugins.
///
/// Construct a `Cellar`, open it, use it. The same API works on every
/// platform — the native filesystem under the folders you give it, IndexedDB
/// on web — and your app code never branches on platform. Flutter apps use
/// `cellar_flutter`, which finds the folders.
///
/// ```dart
/// import 'package:cellar/cellar.dart';
///
/// final cellar = Cellar(
///   name: 'my_app',
///   roots: StorageRoots(
///     support: '/var/lib/my_app',
///     cache: '/var/cache/my_app',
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
///   case MaterializedFile(:final path): // native: a filesystem path
///     print(path);
///   case MaterializedUri(:final uri): // web: a blob URL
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
///     'pending_uploads': BucketConfig(
///       lifecycle: Lifecycle.scratch(),
///     ),
///   },
///   defaultBucket: 'main',
///   keyPrefix: 'user/ada',
///   encryption: CellarEncryption(
///     encryptor: myEncryptor,
///     keyResolver: myKeyResolver,
///   ),
/// );
/// await cellar.open();
///
/// await cellar.write('thumb/x', smallBytes, bucket: 'image_cache');
/// ```
///
/// ## Custom native path
///
/// Use `Cellar.atPath` when you need a path the standard constructor
/// doesn't resolve itself (Downloads, external storage, iOS Library).
/// Native-only — throws on web.
///
/// ## Custom backend stacks
///
/// `import 'package:cellar/cellar_lowlevel.dart';` exposes the raw
/// backends and decorators (`FileSystemBackend`, `EncryptedBackend`,
/// `ChunkedBackend`, `StorageScope`). Compose your own stack and pass
/// it to `Cellar.withBackends`.
library;

// ── The class ──────────────────────────────────────────────────────
export 'src/cellar/cellar.dart' show Cellar;
export 'src/cellar/cellar_change.dart'
    show CellarChange, KeyChanged, PrefixChanged;
export 'src/cellar/cellar_encryption.dart' show CellarEncryption;
export 'src/cellar/lifecycle.dart'
    show EvictionOrder, EvictionReason, Lifecycle;
export 'src/cellar/lifecycle_runner.dart' show EvictionErrorCallback;
export 'src/cellar/storage_roots.dart';
export 'src/cellar/bucket_config.dart' show BucketConfig, defaultBucketName;

// ── Result + handle types you'll touch in regular use ───────────────
export 'src/core/object_info.dart' show ObjectInfo;
export 'src/core/object_verifier.dart' show VerifyOutcome;
export 'src/core/list_page.dart' show ListPage, ObjectEntry;
export 'src/core/materialized_object.dart'
    show MaterializedFile, MaterializedObject, MaterializedUri;
export 'src/core/volume.dart' show Volume, VolumeDirectory, VolumeIndexedDb;
export 'src/cellar/volumes.dart' show Volumes;
export 'src/core/durability.dart' show Durability;
export 'src/core/storage_persistence.dart' show StoragePersistence;

// ── Bring-your-own interfaces (encryption is optional) ──────────────
export 'src/decorators/encrypted/object_encryptor.dart' show ObjectEncryptor;
export 'src/decorators/encrypted/encryption_key_resolver.dart'
    show EncryptionKeyResolver;

// ── Errors — typed, sealed; pattern-match in catch blocks ───────────
export 'src/core/errors.dart';

// ── Helpers apps may want ───────────────────────────────────────────
export 'src/core/key_validation.dart' show validateKey, validatePrefix;
export 'src/core/metadata_validation.dart' show validateMetadata;
