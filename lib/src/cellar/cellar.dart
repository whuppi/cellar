import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/src/cellar/cellar_change.dart';
import 'package:cellar/src/cellar/default_backend/default_backend.dart';
import 'package:cellar/src/backends/file_system/file_system_backend.dart';
import 'package:cellar/src/core/conditions.dart';
import 'package:cellar/src/core/durability.dart';
import 'package:cellar/src/core/errors.dart';
import 'package:cellar/src/core/list_page.dart';
import 'package:cellar/src/core/materialized_object.dart';
import 'package:cellar/src/core/object_info.dart';
import 'package:cellar/src/core/object_verifier.dart';
import 'package:cellar/src/core/storage_backend.dart';
import 'package:cellar/src/core/storage_persistence.dart';
import 'package:cellar/src/core/write_options.dart';
import 'package:cellar/src/decorators/encrypted/encrypted_backend.dart';
import 'package:cellar/src/cellar/cellar_encryption.dart';
import 'package:cellar/src/cellar/storage_roots.dart';
import 'package:cellar/src/cellar/storage_scope.dart';
import 'package:cellar/src/cellar/lifecycle.dart';
import 'package:cellar/src/cellar/lifecycle_runner.dart';
import 'package:cellar/src/cellar/persistence_notice.dart';
import 'package:cellar/src/cellar/bucket_config.dart';
import 'package:cellar/src/cellar/volumes.dart';

/// Cross-platform object storage.
///
/// ## Lifecycle
///
/// Cellar has an explicit, symmetric lifecycle:
///
/// 1. **Construct** — `Cellar(...)`. Synchronous. Validates args, stores
///    configuration. No IO.
/// 2. **Open** — `await cellar.open()`. Asynchronous. Sets up the
///    backend stack, creates bucket directories, applies OS-level
///    hints (iCloud exclusion), runs `wipeOnOpen` lifecycle rules,
///    starts the lifecycle timer.
/// 3. **Use** — `cellar.write()`, `cellar.read()`, etc. All async.
///    Operations on an unopened cellar throw [StateError].
/// 4. **Dispose** — `await cellar.dispose()`. Stops the lifecycle timer
///    and releases resources. After dispose, the cellar is unusable.
///
/// ## Three constructors — one lifecycle
///
/// ```dart
/// // Standard: platform-default storage (filesystem on native, IndexedDB on web).
/// final cellar = Cellar(
///   name: 'my_app',
///   buckets: {
///     'main':  BucketConfig(),
///     'cache': BucketConfig(lifecycle: Lifecycle.cache(maxBytes: 100 << 20)),
///   },
///   defaultBucket: 'main',
///   keyPrefix: 'user/$uid',
///   encryption: myEncryption,
/// );
/// await cellar.open();
///
/// // Custom native path (Downloads, external storage, iOS Library, …).
/// // Native only; throws on web.
/// final cellar = Cellar.atPath(
///   '/Users/alice/Downloads',
///   name: 'exports',
/// );
/// await cellar.open();
///
/// // Pre-built backends (tests, DynamoDB, any substrate).
/// final cellar = Cellar.withBackends(
///   {'main': InMemoryBackend()},
///   defaultBucket: 'main',
/// );
/// await cellar.open();
/// ```
///
/// All three variants run the same [open] sequence — same lifecycle
/// initialization, same tombstone sweep, same xattr application. No
/// variant "skips" init.
///
/// ## Two structural concepts
///
/// - **Bucket** — named data category. Each bucket is a logically
///   separated storage area that can be wiped independently and may have
///   its own [Lifecycle] policy.
/// - **keyPrefix** — string stamped onto every key inside the cellar.
///   Most commonly used for tenant scoping (`'user/$uid'`), but the
///   mechanism is general (migration prefixes, test isolation, etc.).
///
/// One cellar has one `keyPrefix`; all buckets share it. For multiple
/// namespaces alive at once, open multiple cellars.
///
/// See `docs/architecture.md` for the full model.
class Cellar {
  /// Standard constructor — platform-default storage.
  ///
  /// Filesystem on native (`getApplicationSupportDirectory()` by default,
  /// `getApplicationCacheDirectory()` for buckets with
  /// `lifecycle.inCacheRoot: true`). IndexedDB on web (one database per
  /// bucket, named `${name}__${bucket}`).
  Cellar({
    required this.name,
    Map<String, BucketConfig>? buckets,
    String defaultBucket = defaultBucketName,
    this.keyPrefix,
    CellarEncryption? encryption,
    this.onEvictionError,
    this.onNotice,
    StorageRoots? roots,
  }) : _buckets = _resolveBuckets(buckets, defaultBucket),
       _defaultBucket = defaultBucket,
       _encryption = encryption,
       _origin = _Origin.platform,
       _providedBackends = null,
       _roots = roots,
       _atPath = null;

  /// Open at a dev-supplied native filesystem path.
  ///
  /// Use when you need a path that the standard [Cellar] constructor
  /// doesn't cover — Downloads, external storage, iOS Library, Photos
  /// directories, anything you got from the platform yourself.
  ///
  /// [path] is treated as the root; buckets become subdirectories
  /// (`$path/$bucket`). With encryption, `$path/.cellar-plaintext/$bucket`
  /// holds the decrypted copies that [materialize] hands out; it is inside
  /// the folder you chose, so a backup the system does not ask cellar about
  /// may take it.
  ///
  /// Native-only by design. Throws [UnsupportedError] at [open] time
  /// on web (web has no filesystem concept).
  Cellar.atPath(
    String path, {
    required this.name,
    Map<String, BucketConfig>? buckets,
    String defaultBucket = defaultBucketName,
    this.keyPrefix,
    CellarEncryption? encryption,
    this.onEvictionError,
    this.onNotice,
  }) : _buckets = _resolveBuckets(buckets, defaultBucket),
       _defaultBucket = defaultBucket,
       _encryption = encryption,
       _origin = _Origin.atPath,
       _providedBackends = null,
       _roots = null,
       _atPath = path;

  /// Open over a map of pre-built backends.
  ///
  /// Use for tests (in-memory backends) or for substrates the standard
  /// constructor doesn't cover (custom S3, DynamoDB, GCS without S3
  /// interop, your own server).
  ///
  /// Encryption and lifecycle are wrapped around your backends the same
  /// way the standard constructor does, except that the encryption layer gets
  /// no store for decrypted copies: a caller who passes an `EncryptedBackend`
  /// gives it a `decryptCache` of their own. Without one, [materialize]
  /// writes the decrypted copy into the bucket's own backend, under a key
  /// hidden from `list`.
  Cellar.withBackends(
    Map<String, StorageBackend> backends, {
    required String defaultBucket,
    this.keyPrefix,
    CellarEncryption? encryption,
    Map<String, Lifecycle>? lifecycles,
    this.onEvictionError,
  }) : name = null,
       onNotice = null,
       _buckets = _bucketConfigsFor(backends, lifecycles),
       _defaultBucket = defaultBucket,
       _encryption = encryption,
       _origin = _Origin.withBackends,
       _providedBackends = _validateBackends(backends, defaultBucket),
       _roots = null,
       _atPath = null;
  // ══════════════════════════════════════════════════════════════════════
  // CONSTRUCTION (sync)
  // ══════════════════════════════════════════════════════════════════════

  /// The cellar's storage area name. Used to derive bucket directories
  /// on native and IndexedDB database names on web. Null for
  /// [Cellar.withBackends] — caller-supplied backends have no platform
  /// storage area to name.
  final String? name;

  /// Per-bucket configuration (lifecycle, osBackup, …).
  final Map<String, BucketConfig> _buckets;

  /// Bucket used when a method is called without `bucket:`.
  final String _defaultBucket;

  /// Namespace prefix stamped onto every key. Null = no namespace.
  final String? keyPrefix;

  /// Encryption config, or null for plaintext.
  final CellarEncryption? _encryption;

  /// Observer for lifecycle-eviction failures. Null = silent (failed
  /// victims still retry on the next tick). See [EvictionErrorCallback].
  final EvictionErrorCallback? onEvictionError;

  /// Hears, once for each bucket, that the store cannot coordinate with other
  /// instances on it: the filesystem has no file locks (native), or the page has
  /// no Web Locks (web). Two instances on such a store can then remove what
  /// the other is reading or filling, and a total the lifecycle runner keeps
  /// is not exact. It also hears, once for each open, that the browser may
  /// delete the origin's storage without asking (see [requestPersistence]). A
  /// callback that throws never fails an open or a write.
  /// A cellar built over backends of your own ([Cellar.withBackends]) has
  /// none: give the notice callback to the backend you build.
  final void Function(String message)? onNotice;

  /// Internal variant — which origin this cellar was constructed with.
  final _Origin _origin;

  /// Pre-built backends, for [Cellar.withBackends]. Null otherwise.
  final Map<String, StorageBackend>? _providedBackends;

  /// Native filesystem root, for [Cellar.atPath]. Null otherwise.
  final String? _atPath;

  /// Caller-supplied native storage roots for the default constructor.
  /// Required on native at open() — the core never guesses locations.
  /// Web ignores roots (IndexedDB). Flutter apps use cellar_flutter's
  /// openCellar, which supplies them.
  final StorageRoots? _roots;

  /// Bucket scopes built by [open]. Null before open, non-null after.
  Map<String, StorageScope>? _scopes;

  /// Raw backends (pre-encryption), built by [open]. Needed for
  /// `wipeBucket` which bypasses `keyPrefix`.
  Map<String, StorageBackend>? _rawBackends;

  /// The stores encrypted buckets decrypt into for `materialize`, built by
  /// [open] and disposed with the raw backends.
  List<StorageBackend> _plaintextBackends = const [];

  /// Lifecycle runner. Null if no bucket has rules, or before open.
  LifecycleRunner? _lifecycleRunner;

  /// Broadcast sink for [changes]. Closed by [dispose].
  final StreamController<CellarChange> _changes =
      StreamController<CellarChange>.broadcast();

  bool _opened = false;
  bool _disposed = false;

  /// The dispose in flight or done, shared by every [dispose] call.
  Future<void>? _disposing;

  /// In-flight [open] call, shared by concurrent callers so backends and
  /// the lifecycle timer are only ever built once. Reset on failure so a
  /// failed open can be retried.
  Future<void>? _opening;

  // ══════════════════════════════════════════════════════════════════════
  // OPEN / DISPOSE
  // ══════════════════════════════════════════════════════════════════════

  /// True once [open] has completed and before [dispose] has run.
  bool get isOpen => _opened && !_disposed;

  /// Set up backends, apply OS hints, run `wipeOnOpen` lifecycle rules,
  /// load the saved record of each bucket that keeps one (see
  /// `Lifecycle.order`), and start the lifecycle timer.
  ///
  /// Idempotent — calling `open()` on an already-open cellar is a no-op.
  /// Calling `open()` after [dispose] throws [StateError].
  ///
  /// An open that fails throws its error and leaves nothing behind: the
  /// backends this cellar built are disposed (those of [Cellar.withBackends]
  /// stay the caller's) and the lifecycle timer is stopped, so `open()` can be
  /// called again and builds afresh.
  Future<void> open() async {
    if (_disposed) {
      throw StateError('Cellar has been disposed and cannot be opened again.');
    }
    if (_opened) return;

    // Concurrent open() calls share one build — otherwise both would pass
    // the _opened check and double-build backends (leaking the first
    // runner's timer).
    final inFlight = _opening;
    if (inFlight != null) return inFlight;
    final attempt = _openOnce();
    _opening = attempt;
    try {
      await attempt;
    } finally {
      _opening = null;
    }
  }

  Future<void> _openOnce() async {
    for (final entry in _buckets.entries) {
      _checkLifecycle(entry.key, entry.value.lifecycle);
    }
    final rawBackends = <String, StorageBackend>{};
    final plaintextBackends = <StorageBackend>[];
    final scopes = <String, StorageScope>{};
    final runner = LifecycleRunner(
      onEvictionError: onEvictionError,
      onEvicted: (bucket, entry, reason) =>
          _announce(KeyChanged(bucket, entry.key)),
    );

    try {
      for (final entry in _buckets.entries) {
        final bucketName = entry.key;
        final cfg = entry.value;
        final inCacheRoot = cfg.lifecycle?.inCacheRoot ?? false;

        final raw = await _buildRawBackend(
          bucket: bucketName,
          inCacheRoot: inCacheRoot,
          osBackup: cfg.osBackup,
          durability: cfg.durability,
          checksum: cfg.checksum,
          verifyReads: cfg.verifyReads,
        );
        rawBackends[bucketName] = raw;

        var backend = raw;
        final enc = _encryption;
        if (enc != null) {
          final plaintext = await _buildPlaintextBackend(bucketName);
          if (plaintext != null) plaintextBackends.add(plaintext);
          final encrypted = EncryptedBackend(
            inner: backend,
            encryptor: enc.encryptor,
            keyResolver: enc.keyResolver,
            encryptByDefault: enc.encryptByDefault,
            decryptCache: plaintext,
          );
          // What a process that died left there, before any caller can
          // materialize.
          await encrypted.sweepDecryptCache();
          backend = encrypted;
        }
        final scope = scopes[bucketName] = StorageScope(
          backend,
          keyPrefix: keyPrefix,
        );

        if ((cfg.lifecycle?.enforceOnWrite ?? false) &&
            scope.storedBytes == null) {
          throw CapabilityMissingError(
            capability: 'storedBytes',
            backend: backend.runtimeType.toString(),
            needed:
                'Lifecycle.enforceOnWrite of bucket "$bucketName" needs the '
                'stored bytes of its objects, so there is something to '
                'enforce the limit on as writes happen',
          );
        }
        runner.register(bucketName, scope, cfg.lifecycle);
      }

      // Scratch buckets wipe before we hand out the cellar.
      await runner.runWipeOnOpen();
      await runner.loadStates();
    } catch (_) {
      await _abandonOpen(runner, [...rawBackends.values, ...plaintextBackends]);
      rethrow;
    }

    _rawBackends = rawBackends;
    _plaintextBackends = plaintextBackends;
    _scopes = scopes;
    _lifecycleRunner = runner;
    _opened = true;
    await _noticeBestEffort();
  }

  /// Tells [onNotice], once, that the system may delete the storage on its
  /// own, when a bucket meant to last (no lifecycle, or one outside the cache
  /// root) lives where it may. A permission that throws and a notice that
  /// throws are dropped: neither fails an open.
  Future<void> _noticeBestEffort() async {
    final notice = onNotice;
    if (notice == null) return;
    final buckets = [
      for (final entry in _scopes!.entries)
        (
          inCacheRoot: _buckets[entry.key]!.lifecycle?.inCacheRoot ?? false,
          permission: entry.value.persistence,
        ),
    ];
    if (!await lastingStorageIsBestEffort(buckets)) return;
    try {
      notice(
        'The system may delete the storage of this cellar without asking, '
        'to free space: nothing marks it persistent yet. Call '
        'Cellar.requestPersistence from a user action, at the moment the '
        'user saves something they would not want to lose.',
      );
    } catch (_) {
      // A notice is told, never a reason to fail an open.
    }
  }

  /// Undoes a failed [open]: stops the runner and disposes the backends this
  /// cellar built (never ones given to [Cellar.withBackends]), so the cellar
  /// is as it was and [open] can run again. A failure here is dropped: the
  /// error that failed the open is the one the caller gets.
  Future<void> _abandonOpen(
    LifecycleRunner runner,
    Iterable<StorageBackend> built,
  ) async {
    try {
      await runner.dispose();
    } catch (_) {
      // Dropped, as the doc says: the open's own error is reported.
    }
    if (_origin == _Origin.withBackends) return;
    for (final backend in built.toList()) {
      try {
        await backend.dispose();
      } catch (_) {
        // Dropped, as above.
      }
    }
  }

  /// Stop the lifecycle runner, dispose the backends this cellar built,
  /// and release internal references. After dispose, the cellar cannot be
  /// opened again — construct a new one.
  ///
  /// A lifecycle pass that is running stops first: dispose completes after it
  /// has, then it saves the record of each bucket whose marks or size changed
  /// since the last save, and no call reaches a backend once dispose has
  /// returned. Calling
  /// dispose again while it runs waits for the same dispose.
  ///
  /// Ownership rule: backends passed to [Cellar.withBackends] belong to
  /// the caller and are NOT disposed here — dispose them yourself when
  /// you're done with them.
  Future<void> dispose() => _disposing ??= _disposeOnce();

  Future<void> _disposeOnce() async {
    await _lifecycleRunner?.dispose();
    if (_origin != _Origin.withBackends) {
      for (final backend in _rawBackends?.values ?? const <StorageBackend>[]) {
        await backend.dispose();
      }
      for (final backend in _plaintextBackends) {
        await backend.dispose();
      }
    }
    _scopes = null;
    _rawBackends = null;
    _plaintextBackends = const [];
    _disposed = true;
    await _changes.close();
  }

  // ══════════════════════════════════════════════════════════════════════
  // INTROSPECTION
  // ══════════════════════════════════════════════════════════════════════

  /// All configured bucket names.
  List<String> get bucketNames => List.unmodifiable(_buckets.keys);

  /// The default bucket name used when `bucket:` is omitted.
  String get defaultBucket => _defaultBucket;

  // ══════════════════════════════════════════════════════════════════════
  // CHANGES
  // ══════════════════════════════════════════════════════════════════════

  /// Every write this cellar makes, as it lands.
  ///
  /// Broadcast: each event is delivered after the backend call returned,
  /// so a listener that re-reads the key sees the new bytes. Keys and
  /// prefixes are unprefixed (as the caller spelled them) and the bucket
  /// is the resolved one — match with [CellarChange.touches].
  ///
  /// What an engine keeps in a volume belongs to the engine that holds it
  /// open, and a volume is no object, so nothing this cellar does to one
  /// is announced here. A prefix delete that carried volumes announces its
  /// prefix. The stream ends at [dispose].
  Stream<CellarChange> get changes => _changes.stream;

  // ══════════════════════════════════════════════════════════════════════
  // WRITE
  // ══════════════════════════════════════════════════════════════════════

  /// Write [bytes] at [key]. Replaces any existing object.
  ///
  /// Use [writeStream] for large files — [write] buffers the entire
  /// body in memory. Progress reporting is a [writeStream] feature: a
  /// buffered write has no intermediate states to report.
  ///
  /// [ifAbsent] writes only when [key] holds no object ("create once").
  /// [ifMatch] writes only when the object has that `ObjectInfo.etag`
  /// ("write if nobody changed it since I looked"). A condition that does
  /// not hold throws `PreconditionFailedError`, changes nothing and
  /// announces nothing on [changes]. Both together is an [ArgumentError], and
  /// a bucket whose backend has no `capabilities.conditions` throws
  /// `CapabilityMissingError`.
  Future<void> write(
    String key,
    Uint8List bytes, {
    String? bucket,
    String? contentType,
    Map<String, String> metadata = const {},
    bool? encrypt,
    bool ifAbsent = false,
    String? ifMatch,
  }) async {
    checkConditionPair(ifAbsent: ifAbsent, ifMatch: ifMatch);
    await _scopeFor(bucket).write(
      key,
      bytes,
      WriteOptions(
        contentType: contentType,
        metadata: metadata,
        encrypt: encrypt,
        ifAbsent: ifAbsent,
        ifMatch: ifMatch,
      ),
    );
    _announce(KeyChanged(bucket ?? _defaultBucket, key));
  }

  /// Stream bytes into [key]. Constant memory regardless of total size.
  ///
  /// [onProgress] reports bytes consumed from [byteStream] as they are
  /// written; the total is null (a stream's length is unknown until it
  /// ends). Big-file upload UIs pair this with a caller-known size.
  ///
  /// [ifAbsent] and [ifMatch] are as in [write]; a condition that already
  /// does not hold when the call starts fails before [byteStream] is read, and
  /// the one that counts is checked at the commit.
  Future<void> writeStream(
    String key,
    Stream<List<int>> byteStream, {
    String? bucket,
    String? contentType,
    Map<String, String> metadata = const {},
    bool? encrypt,
    void Function(int bytesWritten, int? totalBytes)? onProgress,
    bool ifAbsent = false,
    String? ifMatch,
  }) async {
    checkConditionPair(ifAbsent: ifAbsent, ifMatch: ifMatch);
    await _scopeFor(bucket).writeStream(
      key,
      byteStream,
      WriteOptions(
        contentType: contentType,
        metadata: metadata,
        encrypt: encrypt,
        onProgress: onProgress,
        ifAbsent: ifAbsent,
        ifMatch: ifMatch,
      ),
    );
    _announce(KeyChanged(bucket ?? _defaultBucket, key));
  }

  // ══════════════════════════════════════════════════════════════════════
  // READ
  // ══════════════════════════════════════════════════════════════════════

  /// Read the full body at [key]. Throws `ObjectNotFoundError` if absent.
  Future<Uint8List> read(String key, {String? bucket}) =>
      _scopeForRead(bucket, key).read(key);

  /// Stream the body at [key]. Constant memory; throws on missing key.
  Stream<List<int>> readStream(String key, {String? bucket}) =>
      _scopeForRead(bucket, key).readStream(key);

  /// Read a byte range from [key]. For chunked or encrypted objects,
  /// only the chunks overlapping the range are touched.
  Future<Uint8List> readRange(
    String key, {
    required int start,
    required int length,
    String? bucket,
  }) => _scopeForRead(bucket, key).readRange(key, start: start, length: length);

  // ══════════════════════════════════════════════════════════════════════
  // METADATA
  // ══════════════════════════════════════════════════════════════════════

  /// Metadata for [key]. Returns null if the key is absent.
  Future<ObjectInfo?> head(String key, {String? bucket}) =>
      _scopeFor(bucket).head(key);

  /// True if [key] exists in this bucket.
  Future<bool> exists(String key, {String? bucket}) =>
      _scopeFor(bucket).exists(key);

  /// Reads the stored bytes of [key] once and compares them with the checksum
  /// kept with the object, to notice damage the disk did to them. On the
  /// filesystem only damage that leaves the body's size and modification time
  /// as they were is noticed: a file another program rewrote has another
  /// time, is that program's object, and answers [VerifyOutcome.noChecksum].
  ///
  /// [VerifyOutcome.verified] means the bytes match. [VerifyOutcome.noChecksum]
  /// means the object has no checksum, so nothing was checked: it was written
  /// before the bucket's [BucketConfig.checksum] was set, or the bucket keeps
  /// none and the object has no metadata file that holds one. A mismatch
  /// throws [CorruptedObjectError], a missing key [ObjectNotFoundError], and a
  /// bucket whose stack keeps no checksums [CapabilityMissingError].
  ///
  /// The checksum is a CRC-32 of the bytes as the bucket stores them, so for
  /// an encrypted object it is of the ciphertext, which the encryption
  /// layer's own MACs check on every read as well. It notices damage; it is
  /// not a digest of the content and says nothing of who wrote the bytes.
  Future<VerifyOutcome> verify(String key, {String? bucket}) async {
    final scope = _scopeFor(bucket);
    if (scope.verifier == null) {
      throw CapabilityMissingError(
        key: key,
        capability: 'verifier',
        backend: scope.backend.runtimeType.toString(),
        needed:
            'bucket "${bucket ?? _defaultBucket}" keeps no checksum, so '
            'nothing can be verified',
      );
    }
    return scope.verify(key);
  }

  /// Update metadata for [key] without touching its bytes.
  ///
  /// With [ifMatch] the change is made only when the object has that
  /// `ObjectInfo.etag`; a missing object or another etag throws
  /// `PreconditionFailedError` and announces nothing.
  Future<void> replaceMetadata(
    String key, {
    String? contentType,
    Map<String, String> metadata = const {},
    String? bucket,
    String? ifMatch,
  }) async {
    await _scopeFor(bucket).replaceMetadata(
      key,
      contentType: contentType,
      metadata: metadata,
      ifMatch: ifMatch,
    );
    _announce(KeyChanged(bucket ?? _defaultBucket, key));
  }

  /// Change the metadata of [key]: the metadata with the names in [remove]
  /// taken out and the entries of [set] put in. The content type and the
  /// bytes are untouched. A key in both [set] and [remove] ends up set.
  /// Throws `ObjectNotFoundError` when there is no object, and [ArgumentError]
  /// when [set] uses a name cellar keeps (see `validateMetadata`).
  ///
  /// One step against a crash: the object has the old metadata or the new.
  /// Where the bucket's backend has `capabilities.conditions` it is also safe
  /// against another writer of the same key: two patches at once both land,
  /// and a change that lands between the read and the write makes the patch
  /// read again, at most 16 times, then throw a `WriteError`. With [ifMatch]
  /// it is one attempt on that etag: a missing object or another etag
  /// throws `PreconditionFailedError`. On a backend without conditions it is
  /// a read and a write, and a change made between them is lost.
  Future<void> patchMetadata(
    String key, {
    Map<String, String> set = const {},
    Iterable<String> remove = const {},
    String? bucket,
    String? ifMatch,
  }) async {
    await _scopeFor(
      bucket,
    ).patchMetadata(key, set: set, remove: remove, ifMatch: ifMatch);
    _announce(KeyChanged(bucket ?? _defaultBucket, key));
  }

  // ══════════════════════════════════════════════════════════════════════
  // DELETE
  // ══════════════════════════════════════════════════════════════════════

  /// Delete [key]. No-op if absent.
  ///
  /// With [ifMatch] the object is deleted only when it has that
  /// `ObjectInfo.etag`; a missing object or another etag throws
  /// `PreconditionFailedError` and announces nothing.
  Future<void> delete(String key, {String? bucket, String? ifMatch}) async {
    await _scopeFor(bucket).delete(key, ifMatch: ifMatch);
    _announce(KeyChanged(bucket ?? _defaultBucket, key));
  }

  /// Delete every object whose key starts with [prefix] within the
  /// chosen bucket (honors [keyPrefix]), and then every volume under the same
  /// prefix. A volume that refuses (see [VolumeInUseError]) does not stop the
  /// rest: everything else is removed, and then one error names the volumes
  /// that stayed.
  Future<void> deletePrefix(String prefix, {String? bucket}) async {
    try {
      await _scopeFor(bucket).deletePrefix(prefix);
    } on VolumeInUseError {
      _announce(PrefixChanged(bucket ?? _defaultBucket, prefix));
      rethrow;
    }
    _announce(PrefixChanged(bucket ?? _defaultBucket, prefix));
  }

  // ══════════════════════════════════════════════════════════════════════
  // LIST
  // ══════════════════════════════════════════════════════════════════════

  /// All objects in this bucket whose key starts with [prefix],
  /// with metadata.
  Future<List<ObjectInfo>> list(String prefix, {String? bucket}) =>
      _scopeFor(bucket).list(prefix);

  /// One page of at most [limit] objects whose key starts with [prefix], and
  /// a cursor for the rest: pass the cursor back, with the same [prefix] and
  /// [bucket], to continue; a null cursor means the walk is complete.
  ///
  /// Use it instead of [list] to walk a bucket that is large, or whose
  /// metadata you do not need: nothing holds the whole bucket, and a page
  /// reads no object's metadata. An object that exists for the whole walk is
  /// returned exactly once; one written or deleted during it may be seen or
  /// missed. No order is promised, a page may hold fewer than [limit] entries,
  /// and an entry's size is the bytes the object occupies in the store (for
  /// an encrypted object, as stored): [head] gives the logical size.
  Future<ListPage> listPage(
    String prefix, {
    String? cursor,
    required int limit,
    String? bucket,
  }) => _scopeFor(bucket).listPage(prefix, cursor: cursor, limit: limit);

  /// Same as [list] but returns just the keys.
  Future<List<String>> listKeys(String prefix, {String? bucket}) =>
      _scopeFor(bucket).listKeys(prefix);

  // ══════════════════════════════════════════════════════════════════════
  // COPY / MOVE
  // ══════════════════════════════════════════════════════════════════════

  /// Copy an object (honors keyPrefix), within [bucket] or, when [toBucket]
  /// is another bucket, into it.
  ///
  /// A null [toBucket], or the bucket the object is in, copies within one
  /// bucket. Another bucket is another backend, so the object's bytes are read
  /// and written again.
  Future<void> copy(
    String fromKey,
    String toKey, {
    String? bucket,
    String? toBucket,
  }) async {
    final from = bucket ?? _defaultBucket;
    final to = toBucket ?? from;
    if (to == from) {
      await _scopeFor(from).copy(fromKey, toKey);
    } else {
      await _copyAcrossBuckets(
        fromBucket: from,
        fromKey: fromKey,
        toBucket: to,
        toKey: toKey,
      );
    }
    _announce(KeyChanged(to, toKey));
  }

  /// Move an object, within [bucket] or, when [toBucket] is another bucket,
  /// into it.
  ///
  /// Within one bucket, where the bucket's backend can rename an object (the
  /// filesystem can), the move costs no copy of the object's bytes; elsewhere
  /// it copies the object and then deletes the source. Into another bucket,
  /// two buckets are two backends, so the object's bytes are copied and the
  /// source is deleted afterwards, whatever the backends are; a crash between
  /// the two leaves the object in both buckets.
  ///
  /// A move onto the same key in the same bucket leaves the object as it is
  /// and announces nothing on [changes]; a missing object still throws
  /// `ObjectNotFoundError`.
  Future<void> move(
    String fromKey,
    String toKey, {
    String? bucket,
    String? toBucket,
  }) async {
    final from = bucket ?? _defaultBucket;
    final to = toBucket ?? from;
    if (to == from) {
      await _scopeFor(from).move(fromKey, toKey);
      if (fromKey == toKey) return;
    } else {
      await _copyAcrossBuckets(
        fromBucket: from,
        fromKey: fromKey,
        toBucket: to,
        toKey: toKey,
      );
      await _scopeFor(from).delete(fromKey);
    }
    _announce(KeyChanged(from, fromKey));
    _announce(KeyChanged(to, toKey));
  }

  /// The copy itself, without announcing it. Bulk callers announce one
  /// prefix change for the whole run instead of one event per key.
  Future<void> _copyAcrossBuckets({
    required String fromBucket,
    required String fromKey,
    required String toBucket,
    required String toKey,
  }) async {
    final src = _scopeFor(fromBucket);
    final dst = _scopeFor(toBucket);
    final stream = src.readStream(fromKey);
    final head = await src.head(fromKey);
    await dst.writeStream(
      toKey,
      stream,
      WriteOptions(
        contentType: head?.contentType,
        metadata: head?.metadata ?? const {},
      ),
    );
  }

  /// Copy every object under [fromPrefix] in [fromBucket] to [toPrefix]
  /// in [toBucket], each landing at `toPrefix + rest` where `rest` is
  /// the key past [fromPrefix], and then every volume under the same prefix
  /// the same way. Raw string-prefix semantics, like [list].
  ///
  /// Objects already under [toPrefix] are left as they are, or replaced when
  /// the same key is copied — a caller that wants a clean target calls
  /// [deletePrefix] on it first. A volume is not replaced: one already at a
  /// destination key throws `KeyConflictError`. A volume that is written
  /// meanwhile and refuses the copy (see [VolumeInUseError]) does not stop
  /// the rest, and one error names those that were not copied.
  Future<void> copyPrefixAcrossBuckets({
    required String fromBucket,
    required String fromPrefix,
    required String toBucket,
    required String toPrefix,
  }) async {
    final src = _scopeFor(fromBucket);
    final keys = await src.listKeys(fromPrefix);
    for (final key in keys) {
      await _copyAcrossBuckets(
        fromBucket: fromBucket,
        fromKey: key,
        toBucket: toBucket,
        toKey: '$toPrefix${key.substring(fromPrefix.length)}',
      );
    }
    final dst = _scopeFor(toBucket);
    final refused = <String>[];
    if (src.backend.capabilities.volumes != null) {
      for (final key in await src.volumeKeys(fromPrefix)) {
        try {
          await src.copyVolumeToScope(
            key,
            dst,
            '$toPrefix${key.substring(fromPrefix.length)}',
          );
        } on VolumeInUseError catch (error) {
          refused.addAll(error.keys);
        }
      }
    }
    _announce(PrefixChanged(toBucket, toPrefix));
    if (refused.isNotEmpty) throw VolumeInUseError(refused);
  }

  // ══════════════════════════════════════════════════════════════════════
  // BUCKET OPERATIONS
  // ══════════════════════════════════════════════════════════════════════

  /// Wipe the entire bucket (every key, ignores [keyPrefix]).
  ///
  /// For per-tenant cleanup, use [deletePrefix] with the empty prefix
  /// instead (that honors keyPrefix).
  ///
  /// The volumes of the bucket go with its objects. A volume that refuses (see
  /// [VolumeInUseError]) does not stop the rest: everything else is removed,
  /// and then one error names the volumes that stayed.
  Future<void> wipeBucket(String bucket) async {
    final raw = _requireBucket(bucket);
    await raw.deletePrefix('');
    try {
      await StorageScope(raw).deleteVolumesUnder('');
    } on VolumeInUseError {
      _announce(PrefixChanged(bucket, ''));
      rethrow;
    }
    _announce(PrefixChanged(bucket, ''));
  }

  /// Objects `moveBucket` reads from the source at once: a page of keys and
  /// sizes, never an object's metadata.
  static const int _moveBucketPageSize = 100;

  /// Migrate keys from one bucket to another. Optional [filter]
  /// lets you move only matching keys; it receives each key as you wrote it,
  /// the keys of volumes included.
  ///
  /// The bucket is walked a page at a time, so nothing holds the whole bucket
  /// or reads every object's metadata at once. Each object is copied to
  /// [toBucket] and then deleted from [fromBucket]: two buckets are two
  /// backends, so the move costs the object's bytes twice, whatever the
  /// backends are, and a crash between the two steps leaves the object in
  /// both buckets. The volumes move after the objects, each as `Volumes.move`
  /// says; a volume that refuses (see [VolumeInUseError]) does not stop the
  /// rest, and one error names those that stayed.
  ///
  /// [fromBucket] and [toBucket] must differ: moving a bucket onto itself
  /// throws [ArgumentError] before anything moves.
  Future<void> moveBucket({
    required String fromBucket,
    required String toBucket,
    bool Function(String key)? filter,
  }) async {
    if (fromBucket == toBucket) {
      throw ArgumentError.value(
        toBucket,
        'toBucket',
        'must differ from fromBucket',
      );
    }
    final src = _scopeFor(fromBucket);
    // A page's keys are scope-relative already: the keys the caller wrote.
    // Deleting the keys a page returned never costs the walk an object that
    // stays, since a page promises every object that exists for the whole
    // walk.
    String? cursor;
    do {
      final page = await src.listPage(
        '',
        cursor: cursor,
        limit: _moveBucketPageSize,
      );
      for (final entry in page.entries) {
        final key = entry.key;
        if (filter != null && !filter(key)) continue;
        await _copyAcrossBuckets(
          fromBucket: fromBucket,
          fromKey: key,
          toBucket: toBucket,
          toKey: key,
        );
        await src.delete(key);
      }
      cursor = page.cursor;
    } while (cursor != null);
    final dst = _scopeFor(toBucket);
    final refused = <String>[];
    if (src.backend.capabilities.volumes != null) {
      for (final key in await src.volumeKeys('')) {
        if (filter != null && !filter(key)) continue;
        try {
          await src.moveVolumeToScope(key, dst, key);
        } on VolumeInUseError catch (error) {
          refused.addAll(error.keys);
        }
      }
    }
    _announce(PrefixChanged(fromBucket, ''));
    _announce(PrefixChanged(toBucket, ''));
    if (refused.isNotEmpty) throw VolumeInUseError(refused);
  }

  // ══════════════════════════════════════════════════════════════════════
  // VOLUMES
  // ══════════════════════════════════════════════════════════════════════

  /// The volumes of this cellar: spaces an engine keeps open and rewrites in
  /// place (a database, an index, a model), made by key and handed to the
  /// engine in the form its substrate has: a folder on native, an IndexedDB
  /// database on web. See [Volumes] for the contract.
  ///
  /// Throws [CapabilityMissingError] from every call on a bucket whose
  /// backend has no substrate an engine can open in place (an in-memory
  /// backend, a remote store).
  late final Volumes volumes = Volumes(_scopeFor);

  // ══════════════════════════════════════════════════════════════════════
  // MATERIALIZE
  // ══════════════════════════════════════════════════════════════════════

  /// Make [key] available as a platform-local handle: a filesystem path
  /// on native, a Blob URL on web. Pass it to FFI, native plugins, or
  /// browser APIs — anything outside Dart streams.
  ///
  /// See `ObjectMaterializer.materialize` for the full per-backend behavior
  /// matrix and the meaning of [decrypt] / [exclusive]. Always call
  /// [MaterializedObject.dispose] when done. A bucket whose backend hands out
  /// no handle throws [CapabilityMissingError].
  Future<MaterializedObject> materialize(
    String key, {
    String? bucket,
    bool decrypt = true,
    bool exclusive = false,
  }) => _scopeForRead(
    bucket,
    key,
  ).materialize(key, decrypt: decrypt, exclusive: exclusive);

  // ══════════════════════════════════════════════════════════════════════
  // LIFECYCLE
  // ══════════════════════════════════════════════════════════════════════

  /// Run a lifecycle pass now instead of waiting for the next timer tick —
  /// e.g. after a bulk import that blew past a cache cap. Completes when the
  /// pass has ended, and throws what made it fail.
  ///
  /// With no [bucket], runs a pass for every bucket that has a `maxAge` or
  /// `maxBytes`, one after another, and does nothing when none has. A bucket
  /// runs one pass at a time: a pass asked for while one is running waits for
  /// one extra pass, shared by every caller that asks meanwhile.
  ///
  /// Throws [ArgumentError] when [bucket] is unknown or has neither `maxAge`
  /// nor `maxBytes`.
  Future<void> runLifecycle({String? bucket}) async {
    final runner = _lifecycleRunner;
    if (bucket == null) {
      await runner?.evaluateAll();
      return;
    }
    _assertOpen();
    final lifecycle = _lifecycleOf(bucket);
    if (lifecycle == null ||
        (lifecycle.maxAge == null && lifecycle.maxBytes == null)) {
      throw ArgumentError.value(
        bucket,
        'bucket',
        'has no maxAge or maxBytes to run',
      );
    }
    await runner!.evaluate(bucket);
  }

  /// Evict the oldest objects of [bucket] (the default bucket when null)
  /// until it holds at most [bytes] stored bytes, and answer the stored bytes
  /// it holds afterwards.
  ///
  /// The answer is more than [bytes] when what is left may not be evicted
  /// (see `Lifecycle.canEvict`). Age rules do not apply, and each evicted
  /// object reaches `Lifecycle.onEvicted` with `EvictionReason.shrinkTo`.
  /// The bucket's lifecycle can have no rules at all.
  ///
  /// Throws [ArgumentError] when [bytes] is negative, [bucket] is unknown, or
  /// the bucket has no [Lifecycle].
  Future<int> shrinkTo(int bytes, {String? bucket}) async {
    _assertOpen();
    if (bytes < 0) {
      throw ArgumentError.value(bytes, 'bytes', 'must not be negative');
    }
    final name = bucket ?? _defaultBucket;
    if (_lifecycleOf(name) == null) {
      throw ArgumentError.value(name, 'bucket', 'has no Lifecycle');
    }
    return _lifecycleRunner!.shrinkTo(name, bytes);
  }

  /// The stored bytes [bucket] (the default bucket when null) holds: the
  /// quantity `Lifecycle.maxBytes` limits, counted as the bucket stores
  /// objects (an encrypted object counts its stored size).
  ///
  /// The cellar keeps the number from the backend's reports once a walk has
  /// counted it, and answers it with no call of the store. Until then, and
  /// after a change the backend could not measure (a bulk delete) or another
  /// instance on the same store committed a change (see
  /// `BackendCapabilities.otherWriters`), it counts
  /// the bucket with one walk that evicts nothing, after any pass that runs
  /// now. A bucket whose backend reports nothing is counted again on every
  /// call. The bucket can have no [Lifecycle].
  ///
  /// With a [prefix] (a raw string prefix, the empty one included), it is the
  /// stored bytes of the objects whose key starts with it, as the caller wrote
  /// the keys. The prefix is validated as [list] does, then walked a page at
  /// a time with [listPage]: nothing holds every object at once, nothing is
  /// evicted and no running total is kept, so every call asks the store. The
  /// sum of the plain sizes of those objects is the sum over `list(prefix)`.
  ///
  /// Throws [ArgumentError] when [bucket] is unknown or [prefix] is invalid.
  Future<int> storedBytes({String? bucket, String? prefix}) async {
    _assertOpen();
    if (prefix != null) return _scopeFor(bucket).storedBytesUnder(prefix);
    final name = bucket ?? _defaultBucket;
    _lifecycleOf(name);
    return _lifecycleRunner!.countBytes(name);
  }

  /// Whether the system may delete the bytes of [bucket] (the default bucket
  /// when null) on its own.
  ///
  /// A browser may delete everything an origin stored, every bucket and every
  /// volume together, when the device is short of space, and Safari does it
  /// after seven days of use without a visit, until the origin is granted
  /// persistence; the answer is the browser's, asked afresh each time. On
  /// native, a cellar that placed the bucket answers
  /// [StoragePersistence.bestEffort] for a bucket in the cache root
  /// (`Lifecycle.inCacheRoot`), where the system deletes files when it is
  /// short of space, and [StoragePersistence.persistent] for any other. A
  /// bucket whose backend does not say, and every bucket of [Cellar.atPath]
  /// and [Cellar.withBackends], answers [StoragePersistence.unknown].
  ///
  /// Works on every backend and never throws `CapabilityMissingError`. Throws
  /// [ArgumentError] when [bucket] is unknown.
  Future<StoragePersistence> persistence({String? bucket}) {
    final scope = _scopeFor(bucket);
    final permission = scope.persistence;
    if (permission != null) return permission.state();
    return Future.value(_placedPersistence(bucket ?? _defaultBucket));
  }

  /// Asks the system to make the storage of [bucket] (the default bucket when
  /// null) persistent, and answers what holds afterwards, as [persistence]
  /// does. A refusal answers [StoragePersistence.bestEffort]; it never throws.
  ///
  /// Call it from a user's action, at the moment the user saves something
  /// they would not want to lose: a browser may show a prompt, and grants more
  /// readily inside a user gesture, so cellar never asks on its own. On the web
  /// the grant covers the whole origin, so every bucket and volume. Chromium
  /// decides without a prompt; Firefox prompts, and the future completes when
  /// the user has answered, so never wait for it before showing the app. A
  /// storage the cellar placed natively has nothing to request: the answer is
  /// the one [persistence] gives.
  ///
  /// Works on every backend and never throws `CapabilityMissingError`. Throws
  /// [ArgumentError] when [bucket] is unknown.
  Future<StoragePersistence> requestPersistence({String? bucket}) {
    final scope = _scopeFor(bucket);
    final permission = scope.persistence;
    if (permission != null) return permission.request();
    return Future.value(_placedPersistence(bucket ?? _defaultBucket));
  }

  /// The persistence of a bucket whose backend says nothing: known only for a
  /// bucket this cellar placed itself, where the cache root is the one place
  /// the system empties.
  StoragePersistence _placedPersistence(String bucket) {
    if (_origin != _Origin.platform) return StoragePersistence.unknown;
    return _buckets[bucket]!.lifecycle?.inCacheRoot ?? false
        ? StoragePersistence.bestEffort
        : StoragePersistence.persistent;
  }

  /// Throws [ArgumentError] when [lifecycle] asks for a size rule it has no
  /// limit for: the checks a `const` [Lifecycle] makes as asserts, kept in
  /// release builds.
  static void _checkLifecycle(String bucket, Lifecycle? lifecycle) {
    if (lifecycle == null) return;
    final maxBytes = lifecycle.maxBytes;
    final evictTo = lifecycle.evictTo;
    if (lifecycle.enforceOnWrite && maxBytes == null) {
      throw ArgumentError.value(
        bucket,
        'bucket',
        'has enforceOnWrite without a maxBytes',
      );
    }
    if (evictTo == null) return;
    if (maxBytes == null) {
      throw ArgumentError.value(
        bucket,
        'bucket',
        'has evictTo without a maxBytes',
      );
    }
    if (evictTo < 0 || evictTo > maxBytes) {
      throw ArgumentError.value(
        evictTo,
        'evictTo',
        'of bucket "$bucket" must lie between 0 and maxBytes ($maxBytes)',
      );
    }
  }

  /// The lifecycle of [bucket]; null when it has none. Throws
  /// [ArgumentError] for a name that is not a bucket.
  Lifecycle? _lifecycleOf(String bucket) {
    final config = _buckets[bucket];
    if (config == null) {
      throw ArgumentError.value(
        bucket,
        'bucket',
        'unknown bucket; configured: ${_buckets.keys.join(", ")}',
      );
    }
    return config.lifecycle;
  }

  // ══════════════════════════════════════════════════════════════════════
  // INTERNALS
  // ══════════════════════════════════════════════════════════════════════

  /// Put a change on [changes] unless the cellar is already disposed.
  void _announce(CellarChange change) {
    if (_changes.isClosed) return;
    _changes.add(change);
  }

  StorageScope _scopeFor(String? bucket) {
    _assertOpen();
    final name = bucket ?? _defaultBucket;
    final scope = _scopes![name];
    if (scope == null) {
      throw ArgumentError.value(
        bucket,
        'bucket',
        'unknown bucket; configured: ${_scopes!.keys.join(", ")}',
      );
    }
    return scope;
  }

  /// The scope of [bucket] for a read of [key]: the runner marks the key
  /// first, so that a bucket with `EvictionOrder.unreadFirst` keeps what is
  /// read. A read that then fails has marked all the same.
  StorageScope _scopeForRead(String? bucket, String key) {
    final scope = _scopeFor(bucket);
    _lifecycleRunner!.noteRead(bucket ?? _defaultBucket, key);
    return scope;
  }

  StorageBackend _requireBucket(String bucket) {
    _assertOpen();
    final raw = _rawBackends![bucket];
    if (raw == null) {
      throw ArgumentError.value(
        bucket,
        'bucket',
        'unknown bucket; configured: ${_rawBackends!.keys.join(", ")}',
      );
    }
    return raw;
  }

  void _assertOpen() {
    if (!_opened) {
      throw StateError(
        'Cellar not opened. Call `await cellar.open()` before using it.',
      );
    }
    if (_disposed) {
      throw StateError('Cellar is disposed.');
    }
  }

  /// Build the raw (pre-encryption) backend for a bucket, dispatched
  /// on origin: platform-default, custom path, or caller-supplied.
  Future<StorageBackend> _buildRawBackend({
    required String bucket,
    required bool inCacheRoot,
    required bool osBackup,
    required Durability durability,
    required bool checksum,
    required bool verifyReads,
  }) async {
    switch (_origin) {
      case _Origin.platform:
        return initBackendForBucket(
          // Non-null by construction: the platform origin's constructor
          // requires a name.
          name: name!,
          bucket: bucket,
          inCacheRoot: inCacheRoot,
          osBackup: osBackup,
          durability: durability,
          checksum: checksum,
          verifyReads: verifyReads,
          roots: _roots,
          onNotice: onNotice,
        );
      case _Origin.atPath:
        final local = FileSystemBackend(
          '$_atPath/$bucket',
          osBackup: osBackup,
          durability: durability,
          checksum: checksum,
          verifyReads: verifyReads,
          onNotice: onNotice,
        );
        await local.sweepTombstones();
        return local;
      case _Origin.withBackends:
        return _providedBackends![bucket]!;
    }
  }

  /// Build the store an encrypted bucket decrypts into for `materialize`,
  /// outside the bucket: under the cache root for the platform origin, beside
  /// the buckets for [Cellar.atPath]. Null for [Cellar.withBackends], where
  /// the caller builds the encryption layer's cache, and where the platform
  /// has no such store.
  Future<StorageBackend?> _buildPlaintextBackend(String bucket) {
    final String root;
    switch (_origin) {
      case _Origin.platform:
        final roots = _roots;
        if (roots == null) return Future.value();
        root = '${roots.cache}/$name';
      case _Origin.atPath:
        root = _atPath!;
      case _Origin.withBackends:
        return Future.value();
    }
    return initPlaintextBackend(root: root, bucket: bucket, onNotice: onNotice);
  }

  // ── Static helpers used only at construction time ──

  static Map<String, BucketConfig> _resolveBuckets(
    Map<String, BucketConfig>? buckets,
    String defaultBucket,
  ) {
    if (buckets == null) {
      validateBucketName(defaultBucket);
      return {defaultBucket: const BucketConfig()};
    }
    if (buckets.isEmpty) {
      throw ArgumentError('buckets map must not be empty');
    }
    buckets.keys.forEach(validateBucketName);
    if (!buckets.containsKey(defaultBucket)) {
      throw ArgumentError.value(
        defaultBucket,
        'defaultBucket',
        'must be one of: ${buckets.keys.join(", ")}',
      );
    }
    return buckets;
  }

  static Map<String, StorageBackend> _validateBackends(
    Map<String, StorageBackend> backends,
    String defaultBucket,
  ) {
    if (backends.isEmpty) {
      throw ArgumentError('backends map must not be empty');
    }
    backends.keys.forEach(validateBucketName);
    if (!backends.containsKey(defaultBucket)) {
      throw ArgumentError.value(
        defaultBucket,
        'defaultBucket',
        'must be one of: ${backends.keys.join(", ")}',
      );
    }
    return backends;
  }

  static Map<String, BucketConfig> _bucketConfigsFor(
    Map<String, StorageBackend> backends,
    Map<String, Lifecycle>? lifecycles,
  ) {
    final out = <String, BucketConfig>{};
    for (final name in backends.keys) {
      out[name] = BucketConfig(lifecycle: lifecycles?[name]);
    }
    return out;
  }
}

/// Internal — which constructor a [Cellar] was made with.
enum _Origin { platform, atPath, withBackends }
