import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/src/cellar/clear_store.dart';
import 'package:cellar/src/cellar/locked_backend.dart';
import 'package:cellar/src/cellar/bucket_config.dart';
import 'package:cellar/src/cellar/bucket_transfers.dart';
import 'package:cellar/src/cellar/cellar_assembly.dart';
import 'package:cellar/src/cellar/cellar_change.dart';
import 'package:cellar/src/contract/storage_notice.dart';
import 'package:cellar/src/decorators/encrypted/cellar_encryption.dart';
import 'package:cellar/src/encryption/encryption_mode.dart';
import 'package:cellar/src/cellar/cellar_origin.dart';
import 'package:cellar/src/cellar/cellar_stores.dart';
import 'package:cellar/src/cellar/lifecycle/lifecycle.dart';
import 'package:cellar/src/cellar/lifecycle/lifecycle_failure.dart';
import 'package:cellar/src/cellar/lifecycle/lifecycle_runner.dart';
import 'package:cellar/src/cellar/storage_roots.dart';
import 'package:cellar/src/cellar/store_access_watch.dart';
import 'package:cellar/src/cellar/volumes.dart';
import 'package:cellar/src/contract/capabilities/object_verifier.dart';
import 'package:cellar/src/contract/capabilities/storage_persistence.dart';
import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/contract/list_page.dart';
import 'package:cellar/src/contract/materialized_object.dart';
import 'package:cellar/src/contract/object_info.dart';
import 'package:cellar/src/contract/storage_backend.dart';
import 'package:cellar/src/contract/store_access.dart';
import 'package:cellar/src/contract/write_options.dart';
import 'package:cellar/src/foundation/sort_in_turns.dart';
import 'package:cellar/src/rules/write_conditions.dart';
import 'package:meta/meta.dart';

/// Cross-platform object storage.
///
/// ## Lifecycle
///
/// Cellar has an explicit, symmetric lifecycle:
///
/// 1. **Construct** — `Cellar(...)`. Synchronous. Validates args, stores
///    configuration. No IO.
/// 2. **Open** — `await cellar.open()`. Asynchronous. Sets up the
///    backend stack, runs `clearOnOpen` lifecycle rules, starts the
///    lifecycle timer when a bucket has a rule. A bucket that is a folder
///    gets its folder at its first write.
/// 3. **Use** — `cellar.write()`, `cellar.read()`, etc. All async.
///    Operations on an unopened cellar throw [StateError].
/// 4. **Dispose** — `await cellar.dispose()`. Stops the lifecycle timer
///    and releases resources. After dispose, the cellar is unusable.
///
/// ## Two constructors — one lifecycle
///
/// ```dart
/// // Standard: the store this platform opens by default.
/// final cellar = Cellar(
///   name: 'my_app',
///   roots: roots, // your StorageRoots: a store that keeps files needs them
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
/// // Pre-built backends (tests, DynamoDB, any substrate).
/// final cellar = Cellar.withBackends(
///   {'main': myBackend},
///   defaultBucket: 'main',
/// );
/// await cellar.open();
/// ```
///
/// Both variants run the same [open] sequence — same lifecycle
/// initialization, same opening sweep. No variant "skips" init. The backup
/// setting, the durability and the checksum of a backend you pass in are the
/// ones you built it with.
///
/// ## Two structural concepts
///
/// - **Bucket** — named data category. Each bucket is a logically
///   separated storage area that can be cleared independently and may have
///   its own [Lifecycle] policy.
/// - **keyPrefix** — string stamped onto every key inside the cellar.
///   Most commonly used for tenant scoping (`'user/$uid'`), but the
///   mechanism is general (migration prefixes, test isolation, etc.).
///
/// One cellar has one `keyPrefix`; all buckets share it. For multiple
/// namespaces alive at once, open multiple cellars.
///
/// See `docs/ARCHITECTURE.md` for the full model.
final class Cellar {
  /// Standard constructor — the store this platform opens by default.
  ///
  /// A store that keeps files puts each bucket in a folder of its own under
  /// one of the [StorageRoots] you give as `roots`; without them [open] throws
  /// a [StateError].
  ///
  /// For example, on a phone or desktop the bucket is a folder under
  /// `roots.persistent` (or `roots.purgeable` for buckets with
  /// `lifecycle.purgeable: true`), and in a browser it is one database named
  /// `${name}__${bucket}`.
  ///
  /// A store that keeps files puts the decrypted files of [materialize] under
  /// `roots.purgeable`, outside the bucket, and marks them to be left out of the
  /// system's backup where the system has such a mark.
  ///
  /// `onLifecycleError` hears each thing the lifecycle of a bucket could not
  /// do: an object that could not be deleted, a pass, a sweep or a saved record
  /// that failed, a [Lifecycle.canEvict] or a `trustedNow` that threw. Null =
  /// silent; what failed is tried again by a later pass. A throw from this
  /// callback goes once to the zone's uncaught-error handler and fails nothing.
  ///
  /// `onNotice` hears, once for each bucket, that the store cannot coordinate
  /// with other instances on it: it has no file locks, or its page has no lock
  /// manager. Two instances on such a store can then delete what the other is
  /// reading or filling, and a total the lifecycle runner keeps is not exact.
  /// It also hears, once for each open, that the system may delete the store
  /// without asking (see [requestPersistence]). A telling callback: its answer
  /// is not used, and a throw goes once to the zone's uncaught-error handler
  /// and fails nothing.
  ///
  /// `trustedNow` answers the current time from a source the application trusts
  /// more than the device's clock, or null when it has none right now; null
  /// here leaves age deletions to the device's clock. With one, every age
  /// deletion — `maxAge` and the retention of a volume copy in flight —
  /// believes that source and never the device's clock. When the source cannot
  /// answer, objects go on ageing from its last answer plus the time that has
  /// passed since then. Before the first answer of a run, the last answer that
  /// an earlier run saved counts, and with none saved nothing is deleted by
  /// age. An object written before the first answer of a run starts to age at
  /// the first look that hears an answer. A size limit holds in every case. The
  /// dates of your objects, the timers and the order of size eviction stay as
  /// they are.
  ///
  /// It protects against a clock that is wrong at a write and at a look: an
  /// object written while the clock was wrong ages from the trusted time, and
  /// keeps the date it was given for display. A stamp written while the cellar
  /// had no `trustedNow` is believed as it is. Cellar never contacts a time
  /// service itself.
  ///
  /// For example, the time your own server sends with each answer. On Android,
  /// the system's network time or Google's TrustedTime are others. An answer
  /// later than 3 seconds counts as none.
  ///
  /// `heldStoreWait` is how long an open waits on a store that an older build
  /// holds before it gives up with a `StoreHeldError`; null for no limit.
  /// Another instance can hold a store closed, and the bound applies only then;
  /// a store that no other instance can hold never waits. The caller's own
  /// backends of [Cellar.withBackends] take their own bound.
  Cellar({
    required this.name,
    Map<String, BucketConfig>? buckets,
    String defaultBucket = defaultBucketName,
    this.keyPrefix,
    this._encryption,
    this._onLifecycleError,
    this._onNotice,
    this._trustedNow,
    this._roots,
    this._heldStoreWait = const Duration(seconds: 10),
  }) : _buckets = CellarAssembly.resolveBuckets(buckets, defaultBucket),
       _defaultBucket = defaultBucket,
       _origin = CellarOrigin.platform,
       _providedBackends = null;

  /// Open over a map of pre-built backends.
  ///
  /// Use for tests (in-memory backends) or for substrates the standard
  /// constructor doesn't cover (custom S3, DynamoDB, GCS without S3
  /// interop, your own server).
  ///
  /// Encryption and lifecycle are wrapped around your backends the same
  /// way the standard constructor does, except that the encryption layer gets
  /// no store for decrypted copies: a caller who passes an `EncryptedBackend`
  /// gives it a `plaintextStore` of their own. Without one, [materialize]
  /// makes the decrypted copy a handle of the bucket's own backend, in its
  /// handles folder, outside the bucket's objects. `onNotice` hears it at the
  /// open, once for each such bucket on a `FileSystemBackend`, also under an
  /// `EncryptedBackend` of the caller's own.
  ///
  /// [encryptionModes] says what each bucket holds when [encryption] is given;
  /// one that is not named is [EncryptionMode.required]. It is a map of its own
  /// because the other settings of a `BucketConfig` belong to the backend you
  /// built. A name that is no bucket is an [ArgumentError].
  ///
  /// The name of its bucket is part of every object an `EncryptedBackend`
  /// seals, so one built for another name than its bucket's here is an
  /// [ArgumentError], and so is one beside [encryption], which would seal each
  /// object twice. Both are seen through a `ForwardingBackend`; a wrapper of
  /// your own that is none hides them.
  ///
  /// `onNotice` is the cellar's own notice callback, as in the standard
  /// constructor. A held store is waited for by the `heldStoreWait` of the
  /// caller's own backend, such as `IndexedDbBackend(heldStoreWait:)`. A
  /// notice a backend sends goes to the backend's own `onNotice`, given when
  /// you build it. A throw of either goes once to the zone's uncaught-error
  /// handler and fails nothing.
  ///
  /// `Cellar.dispose` does not dispose a backend you passed in. Dispose the
  /// cellar first, then each backend you built, a wrapper before the backend
  /// inside it. On a system that locks an open file, a store's folder cannot be
  /// deleted or moved until every backend on it is disposed.
  Cellar.withBackends(
    Map<String, StorageBackend> backends, {
    required String defaultBucket,
    this.keyPrefix,
    CellarEncryption? encryption,
    Map<String, Lifecycle>? lifecycles,
    Map<String, EncryptionMode>? encryptionModes,
    this._onLifecycleError,
    this._onNotice,
    this._trustedNow,
  }) : name = null,
       _encryption = encryption,
       _buckets = CellarAssembly.bucketConfigsFor(
         backends,
         lifecycles,
         encryptionModes,
       ),
       _defaultBucket = defaultBucket,
       _origin = CellarOrigin.withBackends,
       _providedBackends = CellarAssembly.validateBackends(
         backends,
         defaultBucket,
         encrypts: encryption != null,
       ),
       _roots = null,
       _heldStoreWait = null;

  late final CellarStores _stores = CellarStores(
    buckets: _buckets,
    trustedNow: _trustedNow,
    onLifecycleError: _onLifecycleError,
    origin: _origin,
    roots: _roots,
    assembly: _assembly,
    accessWatch: _accessWatch,
    encryption: _encryption,
    keyPrefix: keyPrefix,
    disposeSignal: _disposeSignal,
    onNotice: _onNotice,
    defaultBucket: _defaultBucket,
  );

  late final CellarAssembly _assembly = CellarAssembly(
    origin: _origin,
    name: name,
    roots: _roots,
    onNotice: _onNotice,
    heldStoreWait: _heldStoreWait,
    providedBackends: _providedBackends,
  );
  late final StoreAccessWatch _accessWatch = StoreAccessWatch(
    disposeSignal: _disposeSignal,
  );
  late final BucketTransfers _transfers = BucketTransfers(
    defaultBucket: _defaultBucket,
    scopeFor: _stores.scopeFor,
    announce: _stores.announce,
  );
  // ══════════════════════════════════════════════════════════════════════
  // CONSTRUCTION (sync)
  // ══════════════════════════════════════════════════════════════════════

  /// The cellar's storage area name, from which the default store derives
  /// each bucket's folder or database name. Null for [Cellar.withBackends] —
  /// caller-supplied backends have no default storage area to name.
  final String? name;

  /// Per-bucket configuration (lifecycle, excludeFromBackup, …).
  final Map<String, BucketConfig> _buckets;

  /// Bucket used when a method is called without `bucket:`.
  final String _defaultBucket;

  /// Namespace prefix stamped onto every key. Null = no namespace.
  final String? keyPrefix;

  /// Encryption config, or null for plaintext.
  final CellarEncryption? _encryption;

  final void Function(LifecycleFailure failure)? _onLifecycleError;
  final void Function(StorageNotice notice)? _onNotice;
  final Future<DateTime?> Function()? _trustedNow;

  /// Null for no limit, and for [Cellar.withBackends], whose backends have a
  /// bound of their own.
  final Duration? _heldStoreWait;

  /// Internal variant — which origin this cellar was constructed with.
  final CellarOrigin _origin;

  /// Pre-built backends, for [Cellar.withBackends]. Null otherwise.
  final Map<String, StorageBackend>? _providedBackends;

  /// Where a store that keeps files may put them: the caller's roots for the
  /// default constructor. A store that keeps no files ignores them. Flutter
  /// apps get them resolved by `package:cellar_flutter`'s `openCellar`;
  /// servers and CLIs pass their configured directories.
  final StorageRoots? _roots;

  /// Completes in the first synchronous step of [dispose]: every wait of an
  /// [open] that runs ends there, and the open takes back what it built.
  final Completer<void> _disposeSignal = Completer<void>();

  // ══════════════════════════════════════════════════════════════════════
  // OPEN / DISPOSE
  // ══════════════════════════════════════════════════════════════════════

  /// True once [open] has completed and until [dispose] starts.
  bool get isOpen => _stores.isOpen;

  /// Set up backends, run `clearOnOpen` lifecycle rules, load the saved record
  /// of each bucket that keeps one (see `Lifecycle.order`), and start the
  /// lifecycle timer when a bucket has a rule. The backup setting of a bucket
  /// is applied later, at the first call that uses the bucket (see
  /// [BucketConfig.excludeFromBackup]).
  ///
  /// Idempotent — calling `open()` on an already-open cellar returns at once.
  /// Calling `open()` after [dispose] throws [StateError].
  ///
  /// An open that fails throws its error and keeps nothing running: the
  /// backends this cellar built are disposed (those of [Cellar.withBackends]
  /// stay the caller's) and the lifecycle timer is stopped, so `open()` can be
  /// called again and builds afresh. What a `clearOnOpen` rule deleted before
  /// the failure stays deleted.
  Future<void> open() => _stores.open();

  /// Stop the lifecycle runner, dispose the backends this cellar built,
  /// and release internal references. After dispose, the cellar cannot be
  /// opened again — construct a new one.
  ///
  /// A lifecycle pass that is running stops first: dispose completes after it
  /// has, then it saves the record of each bucket whose marks, size or saved
  /// times changed since the last save, and the lifecycle runner calls no
  /// backend once dispose has returned. All of that has 5 seconds in all, for
  /// any number of buckets: work that is still in a call of its store then is
  /// not waited for any longer, and dispose releases the rest and throws a
  /// [LifecycleStopTimeoutError]. The backends this cellar built are then
  /// disposed side by side, each within 5 seconds, so dispose returns within 10
  /// seconds in all. A backend of your own adds nothing to that, and takes its
  /// own time when you dispose it. Calling dispose again while it runs waits for
  /// the same dispose.
  ///
  /// The [changes] stream ends, and a listener gets its done event when it
  /// next runs; a listener that is paused does not hold dispose.
  ///
  /// Ownership rule: backends passed to [Cellar.withBackends] belong to
  /// the caller and are NOT disposed here — dispose them yourself when
  /// you're done with them.
  Future<void> dispose() => _stores.dispose();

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
  /// An event means the key or prefix may have changed. A call that fails after
  /// it began to change the store announces too. Events reach a listener in
  /// the order their calls returned.
  ///
  /// What an engine keeps in a volume belongs to the engine that holds it
  /// open, and a volume is no object, so nothing this cellar does to one
  /// is announced here. Nor is the clear of a bucket with
  /// `Lifecycle.clearOnOpen`, which runs inside [open]. The stream ends at [dispose], when a listener next runs.
  Stream<CellarChange> get changes => _stores.changes;

  /// The store access of this cellar: the worst of its buckets' accesses,
  /// superseded before read-only before held before free, read as it is now.
  /// Free before [open] and after [dispose].
  ///
  /// Another instance can hold a store closed; a store no other instance can
  /// hold stays free. Once it is [StoreAccess.supersededByNewerBuild], the app
  /// reloads the page to use the store again.
  StoreAccess get storeAccess => _accessWatch.storeAccess;

  /// Each change of [storeAccess], as a broadcast stream of the worst value
  /// after the change. It ends at [dispose].
  Stream<StoreAccess> get storeAccessChanges => _accessWatch.controller.stream;

  // ══════════════════════════════════════════════════════════════════════
  // WRITE
  // ══════════════════════════════════════════════════════════════════════

  /// Write [bytes] at [key]. Replaces any existing object.
  ///
  /// A write is atomic: a crash in the middle leaves the previous object whole,
  /// and a reader never sees part of the new one. Concurrent writes to one key
  /// are safe: the last to commit wins, whole, with its own bytes, content type
  /// and metadata.
  ///
  /// Use [writeStream] for large files — [write] buffers the entire
  /// body in memory. Progress reporting is a [writeStream] feature: a
  /// buffered write has no intermediate states to report.
  ///
  /// [ifAbsent] writes only when [key] holds no object ("create once").
  /// [ifMatch] writes only when the object has that `ObjectInfo.etag`
  /// ("write if nobody changed it since I looked"). A condition that does
  /// not hold throws `PreconditionFailedError`, leaves the object as it was
  /// and announces nothing on [changes]. Both together is an [ArgumentError],
  /// and a bucket whose backend has no `capabilities.conditions` throws
  /// `CapabilityMissingError`.
  ///
  /// Not for: a large body or a source that is a stream; use writeStream.
  /// Not for: several keys as one step (no API; a README pattern).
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
    await announcingChange(
      (steps) => steps.step(
        () => _stores
            .scopeFor(bucket)
            .write(
              key,
              bytes,
              WriteOptions(
                contentType: contentType,
                metadata: metadata,
                encrypt: encrypt,
                ifAbsent: ifAbsent,
                ifMatch: ifMatch,
              ),
            ),
      ),
      [KeyChanged(bucket ?? _defaultBucket, key)],
      _stores.announce,
    );
  }

  /// Stream bytes into [key]. Constant memory regardless of total size.
  ///
  /// A write is atomic, as [write] is: a stream that fails leaves the previous
  /// object untouched.
  ///
  /// [onProgress] reports bytes consumed from [byteStream] as they are
  /// written; the total is null (a stream's length is unknown until it
  /// ends). Big-file upload UIs pair this with a caller-known size.
  ///
  /// [ifAbsent] and [ifMatch] are as in [write]; a condition that already
  /// does not hold when the call starts fails before [byteStream] is read, and
  /// the one that counts is checked at the commit.
  ///
  /// Not for: a write that must survive the app's restart.
  /// Not for: a large file already on disk without passing its bytes through Dart (no call in 2.0.0; this call serves it at the cost of a read of the file).
  /// Not for: several keys as one step (no API; a README pattern).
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
    await announcingChange(
      (steps) => steps.step(
        () => _stores
            .scopeFor(bucket)
            .writeStream(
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
            ),
      ),
      [KeyChanged(bucket ?? _defaultBucket, key)],
      _stores.announce,
    );
  }

  // ══════════════════════════════════════════════════════════════════════
  // READ
  // ══════════════════════════════════════════════════════════════════════

  /// Read the full body at [key]. Throws `ObjectNotFoundError` if absent.
  ///
  /// It can wait while another instance changes or moves the object. It can fail
  /// with `ReadError` when that instance holds the object longer than the
  /// store's lock wait.
  ///
  /// Not for: anything large, read in order; use readStream.
  /// Not for: anything large, read in several ranges.
  Future<Uint8List> read(String key, {String? bucket}) =>
      _stores.scopeForRead(bucket, key).read(key);

  /// Stream the body at [key]. Constant memory; throws on missing key.
  ///
  /// Each list it gives is yours to keep or to write over: cellar neither reads
  /// nor changes it afterwards.
  ///
  /// It can wait while another instance changes or moves the object. It can fail
  /// with `ReadError` when that instance holds the object longer than the
  /// store's lock wait.
  ///
  /// Not for: seeking.
  Stream<List<int>> readStream(String key, {String? bucket}) =>
      _stores.scopeForRead(bucket, key).readStream(key);

  /// Read a byte range from [key]. For chunked or encrypted objects,
  /// only the chunks overlapping the range are touched.
  ///
  /// It can wait while another instance changes or moves the object. It can fail
  /// with `ReadError` when that instance holds the object longer than the
  /// store's lock wait.
  ///
  /// Not for: several ranges that must agree.
  Future<Uint8List> readRange(
    String key, {
    required int start,
    required int length,
    String? bucket,
  }) => _stores
      .scopeForRead(bucket, key)
      .readRange(key, start: start, length: length);

  // ══════════════════════════════════════════════════════════════════════
  // METADATA
  // ══════════════════════════════════════════════════════════════════════

  /// Metadata for [key]. Returns null if the key is absent.
  ///
  /// Not for: many objects collected at once; use list.
  /// Not for: many objects one by one; use walk.
  Future<ObjectInfo?> head(String key, {String? bucket}) =>
      _stores.scopeFor(bucket).head(key);

  /// True if [key] exists in this bucket.
  ///
  /// Not for: the facts of the object; use head.
  Future<bool> exists(String key, {String? bucket}) =>
      _stores.scopeFor(bucket).exists(key);

  /// Reads the stored bytes of [key] once and compares them with the checksum
  /// kept with the object, to notice damage the disk did to them, or a file
  /// that another program rewrote.
  ///
  /// [VerifyOutcome.verified] means the bytes match. [VerifyOutcome.noChecksum]
  /// means the object has no checksum, so nothing was checked: it was written
  /// before the bucket's [BucketConfig.checksum] was set, or the bucket keeps
  /// none. A mismatch
  /// throws [CorruptedObjectError], a missing key [ObjectNotFoundError], and a
  /// bucket whose stack keeps no checksums [CapabilityMissingError].
  ///
  /// The checksum is a CRC-32 of the bytes as the bucket stores them, so for
  /// an encrypted object it is of the ciphertext, which the encryption
  /// layer's own MACs check on every read as well. It notices damage; it is
  /// not a digest of the content and says nothing of who wrote the bytes.
  Future<VerifyOutcome> verify(String key, {String? bucket}) async {
    final scope = _stores.scopeFor(bucket);
    if (scope.backend.capabilities.verifier == null) {
      throw CapabilityMissingError(
        key: key,
        capability: 'verifier',
        backend: LockedBackend.nameOf(scope.backend),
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
  ///
  /// Not for: new bytes in memory; use write.
  /// Not for: new bytes from a stream; use writeStream.
  /// Not for: several keys as one step (no API; a README pattern).
  Future<void> replaceMetadata(
    String key, {
    String? contentType,
    Map<String, String> metadata = const {},
    String? bucket,
    String? ifMatch,
  }) async {
    await announcingChange(
      (steps) => steps.step(
        () => _stores
            .scopeFor(bucket)
            .replaceMetadata(
              key,
              contentType: contentType,
              metadata: metadata,
              ifMatch: ifMatch,
            ),
      ),
      [KeyChanged(bucket ?? _defaultBucket, key)],
      _stores.announce,
    );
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
  /// start over. After 16 attempts it throws a `WriteBusyError`. With [ifMatch]
  /// it is one attempt on that etag: a missing object or another etag
  /// throws `PreconditionFailedError`. On a backend without conditions it is
  /// a read and a write, and a change made between them is lost.
  ///
  /// Not for: new bytes in memory; use write.
  /// Not for: new bytes from a stream; use writeStream.
  /// Not for: several keys as one step (no API; a README pattern).
  Future<void> patchMetadata(
    String key, {
    Map<String, String> set = const {},
    Iterable<String> remove =
        const {}, // words-ok: Map.remove names the entry a patch deletes
    String? bucket,
    String? ifMatch,
  }) async {
    await announcingChange(
      (steps) => steps.step(
        () => _stores
            .scopeFor(bucket)
            .patchMetadata(key, set: set, remove: remove, ifMatch: ifMatch),
      ),
      [KeyChanged(bucket ?? _defaultBucket, key)],
      _stores.announce,
    );
  }

  // ══════════════════════════════════════════════════════════════════════
  // DELETE
  // ══════════════════════════════════════════════════════════════════════

  /// Delete [key]; a key that is not there is not an error.
  ///
  /// With [ifMatch] the object is deleted only when it has that
  /// `ObjectInfo.etag`; a missing object or another etag throws
  /// `PreconditionFailedError` and announces nothing.
  ///
  /// Not for: several keys as one step (no API; a README pattern).
  Future<void> delete(String key, {String? bucket, String? ifMatch}) =>
      announcingChange(
        (steps) => steps.step(
          () => _stores.scopeFor(bucket).delete(key, ifMatch: ifMatch),
        ),
        [KeyChanged(bucket ?? _defaultBucket, key)],
        _stores.announce,
      );

  /// Delete every object whose key starts with [prefix] within the
  /// chosen bucket (honors [keyPrefix]). Volumes under the prefix are left
  /// alone: `volumes.delete` deletes one, and [clearBucket] deletes them all.
  /// The empty prefix deletes every object that cellar can name; a file in the
  /// bucket's folder that is not cellar's stays.
  ///
  /// Not for: everything of a bucket; use clearBucket.
  Future<void> deletePrefix(String prefix, {String? bucket}) =>
      announcingChange(
        (steps) async {
          final scope = _stores.scopeFor(bucket);
          await steps.manyCommits(
            () => scope.deletePrefix(prefix),
            scope.storedBytes,
          );
        },
        [PrefixChanged(bucket ?? _defaultBucket, prefix)],
        _stores.announce,
      );

  // ══════════════════════════════════════════════════════════════════════
  // LIST
  // ══════════════════════════════════════════════════════════════════════

  /// All objects in this bucket whose key starts with [prefix], with metadata,
  /// sorted by key (by UTF-16 code unit, as `String.compareTo` orders them) on
  /// every platform.
  ///
  /// Not for: a large bucket; use walk.
  Future<List<ObjectInfo>> list(String prefix, {String? bucket}) async {
    final infos = await _stores.scopeFor(bucket).list(prefix);
    return sortInTurns(infos, (a, b) => a.key.compareTo(b.key));
  }

  /// One page of at most [limit] objects whose key starts with [prefix], and
  /// a cursor for the rest: pass the cursor back, with the same [prefix] and
  /// [bucket], to continue; a null cursor means the walk is complete.
  ///
  /// Use it instead of [list] to walk a bucket that is large: nothing holds the
  /// whole bucket. With [withInfo] false, a page reads no object's metadata;
  /// with [withInfo] true, each entry's `info` is what [head] answers for it,
  /// in the same pass. An object that exists for the whole walk is returned
  /// exactly once; one written, replaced or deleted during it may be seen or
  /// missed, and an entry for one that is replaced may carry either version's
  /// facts, or none of its metadata. The order is the store's own, and no order
  /// is promised; a page may hold fewer than
  /// [limit] entries, and an entry's size is the bytes the object occupies in
  /// the store (for an encrypted object, as stored): `info.size` gives the
  /// logical size.
  ///
  /// Not for: going through everything; use walk.
  Future<ListPage> listPage(
    String prefix, {
    String? cursor,
    required int limit,
    String? bucket,
    bool withInfo = false,
  }) => _stores
      .scopeFor(bucket)
      .listPage(prefix, cursor: cursor, limit: limit, withInfo: withInfo);

  /// The objects of this bucket under [prefix], in one pass in no promised
  /// order: see [StorageBackend.walk]. Use it instead of [list] when the
  /// caller can take the objects one by one.
  ///
  /// Not for: a sorted result; use list.
  Stream<ObjectEntry> walk(
    String prefix, {
    bool withInfo = false,
    String? bucket,
  }) => _stores.scopeFor(bucket).walk(prefix, withInfo: withInfo);

  /// Same as [list] but returns just the keys, sorted by UTF-16 code unit.
  ///
  /// Not for: a large bucket; use walk.
  Future<List<String>> listKeys(String prefix, {String? bucket}) async {
    final keys = await _stores.scopeFor(bucket).listKeys(prefix);
    return sortInTurns(keys, (a, b) => a.compareTo(b));
  }

  // ══════════════════════════════════════════════════════════════════════
  // COPY / MOVE
  // ══════════════════════════════════════════════════════════════════════

  /// Copy an object (honors keyPrefix), within [bucket] or, when [toBucket]
  /// is another bucket, into it.
  ///
  /// A null [toBucket], or the bucket the object is in, copies within one
  /// bucket. Another bucket is another backend, so the object's bytes are read
  /// and written again. Such a copy reads one version of the source, by its
  /// etag, or on a backend that keeps none by all that its head says: it starts
  /// over when the source changes between the head and the end
  /// of the body, and after three attempts it throws
  /// [PreconditionFailedError] naming the key.
  ///
  /// An encrypted object stays encrypted, or the call fails before a byte is
  /// stored and the source is untouched: [CapabilityMissingError] when the
  /// destination has no encryption, `EncryptionKeyMissingError` when the
  /// application gives no wrapping key for one of the two places. Another bucket
  /// encrypts the object again, and so does a place with another wrapping key.
  ///
  /// Onto its own key, the copy of an encrypted object seals it again under the
  /// current wrapping key, and one that an [EncryptorFormat] reads moves to
  /// cellar's own format. A write that lands meanwhile is never put back: the copy
  /// starts over from it, and after three attempts it throws [WriteBusyError]. A
  /// backend with no conditions cannot promise that. An object already in
  /// cellar's format keeps its bytes and its times: on cellar's own backends
  /// only its record changes, however large the object is, and that change is as
  /// durable as a write in the bucket.
  ///
  /// With [ifAbsent] the copy lands only when [toKey] holds no object: an
  /// object already there, or one that appears before the copy commits,
  /// throws [PreconditionFailedError] naming [toKey] and leaves the
  /// destination and the source as they were.
  ///
  /// It reads the source as [read] does, and can wait and fail as [read] can.
  ///
  /// Not for: several keys as one step (no API; a README pattern).
  Future<void> copy(
    String fromKey,
    String toKey, {
    String? bucket,
    String? toBucket,
    bool ifAbsent = false,
  }) => _transfers.copy(
    fromKey,
    toKey,
    bucket: bucket,
    toBucket: toBucket,
    ifAbsent: ifAbsent,
  );

  /// Move an object, within [bucket] or, when [toBucket] is another bucket,
  /// into it.
  ///
  /// Within one bucket, where the bucket's backend can rename an object (the
  /// filesystem can), the move costs no copy of the object's bytes; elsewhere,
  /// and always with [ifAbsent], it copies the object and then deletes the
  /// source. Into another bucket,
  /// two buckets are two backends, so the object's bytes are copied and the
  /// source is deleted afterwards, whatever the backends are; a crash between
  /// the two leaves the object in both buckets. When the two buckets are on two
  /// devices, a move is safe against a power cut on cellar's own filesystem
  /// backend; a store or a layer of your own must make its writes durable
  /// itself.
  ///
  /// An encrypted object stays encrypted, as [copy] says. A move of one inside
  /// one bucket copies no bytes where the store can rename: only its data key is
  /// wrapped again, for the new storage key. To a storage key with another
  /// wrapping key it is written again, and then deleted at the source. So is an
  /// object that an [EncryptorFormat] reads, in cellar's own format.
  ///
  /// With [ifAbsent] the move happens only when [toKey] holds no object: an
  /// object already there, or one that appears before the copy commits,
  /// throws [PreconditionFailedError] naming [toKey] and leaves the
  /// destination and the source as they were.
  ///
  /// A move keeps the object's age, as `ObjectInfo.agedFrom` says. With a
  /// `trustedNow`, an object with no age stamp has no age yet: after the move it
  /// ages from the first trusted time it is given, at the move or at a later
  /// pass, and never from the date it was written.
  ///
  /// In an encrypted bucket on a filesystem, an object whose metadata file does
  /// not say truly whether it is encrypted, as an interrupted write of an earlier
  /// release leaves it, first gets a true one. A move that fails after that
  /// leaves the source with the same bytes and a new etag.
  ///
  /// A move onto the same key in the same bucket leaves the object as it is
  /// and announces nothing on [changes]; a missing object still throws
  /// `ObjectNotFoundError`.
  ///
  /// Not for: several keys as one step (no API; a README pattern).
  Future<void> move(
    String fromKey,
    String toKey, {
    String? bucket,
    String? toBucket,
    bool ifAbsent = false,
  }) => _transfers.move(
    fromKey,
    toKey,
    bucket: bucket,
    toBucket: toBucket,
    ifAbsent: ifAbsent,
  );

  /// Copy every object under [fromPrefix] in [bucket] to [toPrefix] in
  /// [toBucket], each landing at `toPrefix + rest` where `rest` is the key
  /// past [fromPrefix], and then every volume under the same prefix the same
  /// way. Raw string-prefix semantics, like [list]. A null [toBucket], or
  /// the bucket the objects are in, copies inside one bucket; another bucket
  /// is another backend, so the bytes and the metadata are written again.
  ///
  /// Objects already under [toPrefix] are left as they are, or replaced when
  /// the same key is copied — a caller that wants a clean target calls
  /// [deletePrefix] on it first. A volume is not replaced: one already at a
  /// destination key throws `KeyConflictError`. A volume that is written
  /// meanwhile and refuses the copy (see [VolumeInUseError]) does not stop
  /// the rest, and one error names those that were not copied.
  ///
  /// Inside one bucket two prefixes overlap when a target key is also a source
  /// key, as in a copy of `a/` to `a/b/` where both `a/x` and `a/b/x` exist: the
  /// call then throws an `ArgumentError` before anything is changed, since one
  /// object would replace another that is still to be read. A copy of a prefix
  /// onto itself, the same prefix in the same bucket, leaves every
  /// object as it is and announces nothing on [changes].
  ///
  /// An encrypted object stays encrypted, as [copy] says. The call stops at the
  /// first object it cannot carry, and the objects before it are done.
  Future<void> copyPrefix(
    String fromPrefix,
    String toPrefix, {
    String? bucket,
    String? toBucket,
  }) => _transfers.copyPrefix(
    fromPrefix,
    toPrefix,
    bucket: bucket,
    toBucket: toBucket,
  );

  /// Move every object under [fromPrefix] in [bucket] to [toPrefix] in
  /// [toBucket], each landing at `toPrefix + rest` where `rest` is the key
  /// past [fromPrefix], and then every volume under the same prefix the same
  /// way. A null [toBucket], or the bucket the objects are in, moves inside
  /// one bucket.
  ///
  /// Inside one bucket, where the bucket's backend offers its mover
  /// (`BackendCapabilities.mover`), each object is moved by the store in one
  /// step, which costs no copy of its bytes where the store can rename an
  /// object. Anywhere else — another bucket, or
  /// a backend without a mover — each object is copied and its source is
  /// deleted with `ifMatch` on the etag the copy read, so a write that lands
  /// on the source meanwhile is not lost: that object stays at its source
  /// with the new version, the copy holds the version before it, and the call
  /// ends there with a [PreconditionFailedError]. On a backend that keeps no
  /// etags the source is looked at once more right before the delete. A write is
  /// lost there when it lands between that look and the delete, or when it left
  /// the size, the time and the metadata as they were. A volume
  /// that refuses (see [VolumeInUseError]) does not stop the rest, and one
  /// error names those that were not moved.
  ///
  /// Inside one bucket two prefixes overlap when a target key is also a source
  /// key, as in a move of `a/` to `a/b/` where both `a/x` and `a/b/x` exist: the
  /// call then throws an `ArgumentError` before anything is changed, since one
  /// object would replace another that is still to be read. A move of a prefix
  /// onto itself, the same prefix in the same bucket, leaves every
  /// object as it is and announces nothing on [changes].
  ///
  /// Each object keeps its age.
  ///
  /// An encrypted object stays encrypted, as [copy] says. The call stops at the
  /// first object it cannot carry, and the objects before it are done.
  ///
  /// A move that fails or is interrupted partway leaves every object either
  /// at its source or at its destination, never in neither: one object is
  /// done whole before the next is started, and an object already at both
  /// places stays at both.
  Future<void> movePrefix(
    String fromPrefix,
    String toPrefix, {
    String? bucket,
    String? toBucket,
  }) => _transfers.movePrefix(
    fromPrefix,
    toPrefix,
    bucket: bucket,
    toBucket: toBucket,
  );

  // ══════════════════════════════════════════════════════════════════════
  // BUCKET OPERATIONS
  // ══════════════════════════════════════════════════════════════════════

  /// Clear the entire bucket (every key, ignores [keyPrefix]), and the whole
  /// reserved space with it when the backend offers `capabilities.clearer`.
  ///
  /// For per-tenant deletion, use [deletePrefix] with the empty prefix
  /// instead (that honors keyPrefix).
  ///
  /// The volumes of the bucket go with its objects. A volume that refuses (see
  /// [VolumeInUseError]) does not stop the rest: everything else is deleted,
  /// the bucket is announced, and then one error names the volumes that
  /// stayed.
  ///
  /// It deletes the objects and the volumes that cellar can name. A file in the
  /// bucket's folder that is not cellar's stays.
  ///
  /// A backend without `capabilities.clearer` deletes its objects and the
  /// volumes it knows, and leaves anything else in its reserved space as it
  /// is: a declared answer to the capability's absence.
  Future<void> clearBucket(String bucket) => announcingChange(
    (steps) async {
      final backend = _stores.scopeFor(bucket).backend;
      await steps.manyCommits(
        () => clearStore(backend),
        backend.capabilities.storedBytes,
      );
    },
    [PrefixChanged(bucket, '')],
    _stores.announce,
  );

  /// Migrate keys from one bucket to another. Optional [filter]
  /// lets you move only matching keys; it receives each key as you wrote it,
  /// the keys of volumes included.
  ///
  /// The bucket is walked a page at a time, so nothing holds the whole bucket
  /// or reads every object's metadata at once. Each object is copied to
  /// [toBucket] and then deleted from [fromBucket]: two buckets are two
  /// backends, so the move costs the object's bytes twice, whatever the
  /// backends are, and a crash between the two steps leaves the object in
  /// both buckets. Two buckets on two devices are as [move] says. The volumes
  /// move after the objects, each as `Volumes.move` says; a volume that refuses
  /// (see [VolumeInUseError]) does not stop the rest, and one error names those
  /// that stayed.
  ///
  /// Each object keeps its age, so an object older than the destination's
  /// `maxAge` is evicted at the destination's next pass.
  ///
  /// An encrypted object stays encrypted, as [copy] says. The call stops at the
  /// first object it cannot carry, and the objects before it are done.
  ///
  /// [fromBucket] and [toBucket] must differ: moving a bucket onto itself
  /// throws [ArgumentError] before anything moves.
  Future<void> moveBucket({
    required String fromBucket,
    required String toBucket,
    bool Function(String key)? filter,
  }) => _transfers.moveBucket(
    fromBucket: fromBucket,
    toBucket: toBucket,
    filter: filter,
  );

  // ══════════════════════════════════════════════════════════════════════
  // VOLUMES
  // ══════════════════════════════════════════════════════════════════════

  /// The volumes of this cellar: spaces an engine keeps open and rewrites in
  /// place (a database, an index, a model), made by key and handed to the
  /// engine in the form its store can host. See [Volumes] for the contract.
  ///
  /// Throws [CapabilityMissingError] from every call on a bucket whose
  /// backend has no substrate an engine can open in place (an in-memory
  /// backend, a remote store).
  late final Volumes volumes = Volumes(_stores.scopeFor);

  // ══════════════════════════════════════════════════════════════════════
  // MATERIALIZE
  // ══════════════════════════════════════════════════════════════════════

  /// Make [key] available as a platform-local handle: a file path of this
  /// device, or a `blob:` URL. Pass it to FFI, platform plugins, or page APIs
  /// — anything outside Dart streams.
  ///
  /// See `ObjectMaterializer.materialize` for the full per-backend behavior
  /// matrix and the meaning of [decrypt] / [privateCopy]. Always call
  /// [MaterializedObject.dispose] when done. A bucket whose backend hands out
  /// no handle throws [CapabilityMissingError].
  ///
  /// Not for: a player, or anything that reads ranges from a URL.
  /// Not for: anything that can call Dart.
  ///
  /// A delete or a write of the key does not wait for a program that reads the
  /// handle, and the handle keeps the bytes it had, unless its
  /// [MaterializedObject.isSnapshot] is false.
  Future<MaterializedObject> materialize(
    String key, {
    String? bucket,
    bool decrypt = true,
    bool privateCopy = false,
  }) => _stores
      .scopeForRead(bucket, key)
      .materialize(key, decrypt: decrypt, privateCopy: privateCopy);

  // ══════════════════════════════════════════════════════════════════════
  // LIFECYCLE
  // ══════════════════════════════════════════════════════════════════════

  /// Run a lifecycle pass now instead of waiting for the next timer tick —
  /// e.g. after a bulk import that blew past a cache cap. Completes when the
  /// pass has ended, and throws what made it fail. A [dispose] that starts
  /// meanwhile ends the wait with no error, also when the pass did not run.
  ///
  /// With no [bucket], runs a pass for every bucket that has a `maxAge` or
  /// `maxBytes`, one after another, and returns at once when none has. A bucket
  /// runs one pass at a time: a pass asked for while one is running waits for
  /// one extra pass, shared by every caller that asks meanwhile.
  ///
  /// Throws [ArgumentError] when [bucket] is unknown or has neither `maxAge`
  /// nor `maxBytes`.
  Future<void> runLifecycle({String? bucket}) async {
    _stores.assertOpen();
    if (bucket == null) {
      await _stores.runner?.evaluateAll();
      return;
    }
    final lifecycle = _stores.lifecycleOf(bucket);
    if (lifecycle == null ||
        (lifecycle.maxAge == null && lifecycle.maxBytes == null)) {
      throw ArgumentError.value(
        bucket,
        'bucket',
        'has no maxAge or maxBytes to run',
      );
    }
    await _stores.runner!.evaluate(bucket);
  }

  /// Evict the oldest objects of [bucket] (the default bucket when null)
  /// until it holds at most [bytes] stored bytes, and answer the stored bytes
  /// it holds afterwards.
  ///
  /// The answer is more than [bytes] when what is left may not be evicted
  /// (see `Lifecycle.canEvict`). Age rules do not apply, and each evicted
  /// object reaches `Lifecycle.onEvicted` with `EvictionReason.shrinkTo`. With a
  /// `trustedNow` the pass still asks it first, and waits up to 3 seconds for
  /// its answer.
  /// The bucket's lifecycle can have no rules at all.
  ///
  /// Throws [ArgumentError] when [bytes] is negative, [bucket] is unknown, or
  /// the bucket has no [Lifecycle].
  Future<int> shrinkTo(int bytes, {String? bucket}) async {
    _stores.assertOpen();
    if (bytes < 0) {
      throw ArgumentError.value(bytes, 'bytes', 'must not be negative');
    }
    final name = bucket ?? _defaultBucket;
    if (_stores.lifecycleOf(name) == null) {
      throw ArgumentError.value(name, 'bucket', 'has no Lifecycle');
    }
    return _stores.runner!.shrinkTo(name, bytes);
  }

  /// The stored bytes [bucket] (the default bucket when null) holds: the
  /// quantity `Lifecycle.maxBytes` limits, counted as the bucket stores
  /// objects (an encrypted object counts its stored size).
  ///
  /// The cellar keeps the number from the backend's reports once a walk has
  /// counted it, and answers it without another walk: it asks the store only
  /// whether another instance has changed it. Until then, and
  /// after a change the backend could not measure (a bulk delete) or another
  /// instance on the same store committed a change (see
  /// `BackendCapabilities.otherWriters`), it counts
  /// the bucket with one walk that evicts nothing, after any pass that runs
  /// now. A bucket whose backend reports nothing is counted again on every
  /// call. The bucket can have no [Lifecycle]. A count is a pass: with a
  /// `trustedNow` it asks that first, and waits up to 3 seconds for its answer.
  ///
  /// With a [prefix] (a raw string prefix, the empty one included), it is the
  /// stored bytes of the objects whose key starts with it, as the caller wrote
  /// the keys. The prefix is validated as [list] does, then walked a page at
  /// a time with [listPage]: nothing holds every object at once, nothing is
  /// evicted and no running total is kept, so every call asks the store. The
  /// sum of the plain sizes of those objects is the sum over `list(prefix)`.
  ///
  /// Throws [ArgumentError] when [bucket] is unknown, and [InvalidKeyError]
  /// when [prefix] is invalid.
  ///
  /// Not for: free space on the device (not cellar's).
  Future<int> storedBytes({String? bucket, String? prefix}) async {
    _stores.assertOpen();
    if (prefix != null) {
      return _stores.scopeFor(bucket).storedBytesUnder(prefix);
    }
    final name = bucket ?? _defaultBucket;
    _stores.lifecycleOf(name);
    return _stores.runner!.countBytes(name);
  }

  /// Whether the system may delete the bytes of [bucket] (the default bucket
  /// when null) on its own.
  ///
  /// The backend that holds the bucket's bytes answers what it knows: site
  /// storage may be deleted whole when space is short, or after a period
  /// without a visit, until the origin is granted persistence, and the
  /// answer is asked afresh each time; a bucket placed where the system
  /// may free space answers [StoragePersistence.bestEffort] where the
  /// system cleans that place file by file, and [StoragePersistence.persistent]
  /// otherwise. A bucket whose backend does not say answers
  /// [StoragePersistence.unknown].
  ///
  /// Works on every backend and never throws `CapabilityMissingError`. Throws
  /// [ArgumentError] when [bucket] is unknown.
  Future<StoragePersistence> persistence({String? bucket}) {
    final scope = _stores.scopeFor(bucket);
    final permission = scope.backend.capabilities.persistence;
    if (permission == null) return Future.value(StoragePersistence.unknown);
    return permission.state();
  }

  /// Asks the system to make the storage of [bucket] (the default bucket when
  /// null) persistent, and answers what holds afterwards, as [persistence]
  /// does. A refusal answers [StoragePersistence.bestEffort]; it never throws.
  ///
  /// Call it from a user's action, at the moment the user saves something
  /// they would not want to lose: a system may show a prompt, and grants
  /// more readily inside a user gesture, so cellar never asks on its own. A
  /// grant covers the whole origin, so every bucket and volume. Some systems
  /// decide without a prompt; some prompt, and the future completes when the
  /// user has answered, so never wait for it before showing the app. A
  /// storage the cellar placed itself has nothing to request: the answer is
  /// the one [persistence] gives.
  ///
  /// Works on every backend and never throws `CapabilityMissingError`. Throws
  /// [ArgumentError] when [bucket] is unknown.
  Future<StoragePersistence> requestPersistence({String? bucket}) {
    final scope = _stores.scopeFor(bucket);
    final permission = scope.backend.capabilities.persistence;
    if (permission == null) return Future.value(StoragePersistence.unknown);
    return permission.request();
  }
}

/// Completes when the passes [Cellar.open] started have ended. Only the
/// tests call it, through this library's src path.
@visibleForTesting
Future<void> cellarOpenPassesIdle(Cellar cellar) {
  final runner = cellar._stores.runner;
  return runner == null
      ? Future<void>.value()
      : lifecycleRunnerOpenPassesIdle(runner);
}
