/// Backend assembly kit for cellar.
///
/// `package:cellar/cellar.dart`'s `Cellar` constructor handles the
/// standard platform + encryption case; this entrypoint exposes the
/// underlying backend pieces so you can compose stacks `Cellar` doesn't
/// cover or wire your own backend.
///
/// Example — encrypted storage rooted at a custom directory, wired into a
/// multi-bucket Cellar:
///
/// ```dart
/// import 'package:cellar/cellar.dart';            // Cellar + facade types
/// import 'package:cellar/backend.dart';   // backend pieces
///
/// final mainBackend = EncryptedBackend(
///   inner: FileSystemBackend('/var/data/main'),
///   bucket: 'main', // its name in the map below
///   encryption: CellarEncryption.withKey(mySuite, wrappingKeyBytes),
/// );
///
/// final cellar = Cellar.withBackends(
///   {'main': mainBackend},
///   defaultBucket: 'main',
///   keyPrefix: 'user/u1',
/// );
/// await cellar.open();
/// ```
///
/// To plug in a brand-new backend (DynamoDB, GCS without S3 interop,
/// an in-memory cache, …), implement `StorageBackend` and pass it to
/// `Cellar.withBackends`. The Cellar surface is identical regardless
/// of the backing store. A backend that offers nothing beyond the
/// contract answers `BackendCapabilities.none()` from `capabilities`.
///
/// To wrap a backend, extend `ForwardingBackend` and override what you
/// change. It passes on `conditions`, `encryption`, `leftovers` and
/// `storeAccess`, and offers no other capability until you pass one through. A wrapper that
/// keeps the keys and the bytes can pass on `clearer`, `ageStamps` and
/// `keyLocks` too.
library;

// The contract every backend implements, plus the types its signatures
// use — a custom backend must be writable against this entrypoint alone.
export 'src/contract/storage_backend.dart' show StorageBackend;
export 'src/contract/object_info.dart' show ObjectInfo;
export 'src/contract/object_seal.dart' show ObjectSeal;
export 'src/contract/list_page.dart'
    show
        ListPage,
        ObjectEntry,
        cursorKey,
        fillInfo,
        validatePageLimit,
        walkOfPages;
export 'src/contract/materialized_object.dart'
    show MaterializedFile, MaterializedObject, MaterializedUri;
export 'src/contract/dispose_guard.dart' show DisposeGuard;
export 'src/contract/durability.dart' show Durability;
export 'src/contract/store_access.dart' show StoreAccess, StoreAccessReporter;
export 'src/contract/storage_notice.dart' show StorageNotice;

// What a backend can do beyond the contract, as a value read from
// `StorageBackend.capabilities`: fourteen fields. The volume host is the first.
export 'src/contract/backend_capabilities.dart' show BackendCapabilities;
export 'src/contract/volume.dart'
    show
        Volume,
        VolumeDirectory,
        VolumeIndexedDb,
        VolumeOpfsDirectory,
        VolumeForm;
export 'src/contract/capabilities/volume_host.dart' show VolumeHost;
export 'src/cellar/volumes.dart' show Volumes;
export 'src/contract/capabilities/object_materializer.dart'
    show ObjectMaterializer;
export 'src/contract/capabilities/object_mover.dart' show ObjectMover;
export 'src/contract/capabilities/other_writers.dart' show OtherWriters;
export 'src/contract/capabilities/leftover_sweeper.dart' show LeftoverSweeper;
export 'src/contract/capabilities/store_clearer.dart' show StoreClearer;
export 'src/contract/capabilities/age_stamper.dart' show AgeStamper;
export 'src/contract/key_locks.dart' show KeyLock, KeyLockSpace, KeyLocks;
export 'src/contract/capabilities/storage_persistence.dart'
    show PersistencePermission, StoragePersistence;
export 'src/contract/capabilities/object_verifier.dart'
    show ObjectVerifier, VerifyOutcome;
export 'src/contract/capabilities/stored_bytes.dart'
    show
        StoredBytesChanged,
        StoredBytesChanging,
        StoredBytesReport,
        StoredBytesReporter,
        StoredBytesEmitter,
        StoredBytesUnknown;

// The typed errors every backend throws — part of the low-level contract.
// A caller assembling backends directly catches these (ObjectNotFoundError,
// ChunkVerificationError, InvalidHeaderError, …) without also importing
// the high-level cellar.dart entrypoint.
export 'src/contract/errors.dart';

// Platform-default raw backend factory — for custom stacks that want a
// local cache layer (remote-backend compositions, test fixtures, etc.).
export 'src/cellar/default_backend/default_backend.dart'
    show initDefaultBackend;
export 'src/cellar/storage_roots.dart';

// Concrete backends. The platform-specific backends are exported via
// conditional re-exports — on the wrong platform they resolve to a
// throwing stub so this barrel is still loadable everywhere (e.g. for
// VM tests that use the library without touching JS).
export 'src/backends/file_system/file_system_backend.dart'
    show FileSystemBackend;
export 'src/backends/indexed_db/indexed_db_backend.dart' show IndexedDbBackend;

// Bring-your-own-crypto interfaces — implement these to plug encryption into
// EncryptedBackend (any crypto library can provide the implementations).
export 'src/decorators/encrypted/object_encryptor.dart'
    show EncryptionHeader, ObjectEncryptor;
export 'src/decorators/encrypted/encryption_key_resolver.dart'
    show EncryptionKeyResolver;

// Decorators — wrap any backend.
export 'src/decorators/encrypted/cellar_encryption.dart'
    show CellarEncryption, LegacyEncryption;
export 'src/decorators/encrypted/encrypted_backend.dart' show EncryptedBackend;
export 'src/encryption/cipher_suite.dart'
    show CipherSuite, SealAuthenticationError, SuiteKey;
export 'src/encryption/encryption_mode.dart' show EncryptionMode;
export 'src/encryption/wrapping_keys.dart'
    show ObjectPlace, WrappingKey, WrappingKeys;

// The part-store kit: a store of records and parts, and the engine that
// turns it into a whole StorageBackend.
export 'src/backends/part_store/part_store.dart'
    show
        PartStore,
        PartStoreCapabilities,
        PartRecord,
        PartKeyPage,
        PartHold,
        PartHolds;
export 'src/backends/part_store/part_store_backend.dart' show PartStoreBackend;

// Upgrades of a format a released version wrote.
export 'src/decorators/chunked_upgrade/chunked_backend_upgrade.dart'
    show ChunkedBackendUpgrade;

// The base for a decorator of your own: forwards the whole contract, with
// `conditions`, `encryption`, `leftovers` and `storeAccess`, and offers no
// other capability until you pass one through.
export 'src/decorators/forwarding/forwarding_backend.dart'
    show ForwardingBackend;

// Key scoping — Cellar uses one StorageScope per bucket, but you
// can wire your own.
export 'src/cellar/storage_scope.dart' show StorageScope;

// Per-call write knobs (folded into Cellar.write's named params at
// the high level — exposed here for callers that go through the
// scope directly).
export 'src/contract/write_options.dart' show WriteOptions;
