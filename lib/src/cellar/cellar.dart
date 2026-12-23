import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/src/cellar/bucket_config.dart';
import 'package:cellar/src/cellar/cellar_change.dart';
import 'package:cellar/src/cellar/cellar_encryption.dart';
import 'package:cellar/src/cellar/default_backend/default_backend.dart';
import 'package:cellar/src/cellar/lifecycle/lifecycle.dart';
import 'package:cellar/src/cellar/lifecycle/lifecycle_runner.dart';
import 'package:cellar/src/cellar/persistence_notice.dart';
import 'package:cellar/src/cellar/storage_roots.dart';
import 'package:cellar/src/cellar/storage_scope.dart';
import 'package:cellar/src/cellar/volumes.dart';
import 'package:cellar/src/contract/capabilities/object_verifier.dart';
import 'package:cellar/src/contract/capabilities/storage_persistence.dart';
import 'package:cellar/src/contract/durability.dart';
import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/contract/list_page.dart';
import 'package:cellar/src/contract/materialized_object.dart';
import 'package:cellar/src/contract/object_info.dart';
import 'package:cellar/src/contract/storage_backend.dart';
import 'package:cellar/src/contract/store_access.dart';
import 'package:cellar/src/contract/write_options.dart';
import 'package:cellar/src/decorators/encrypted/encrypted_backend.dart';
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
///    backend stack, creates bucket directories, applies backup exclusion
///    where the bucket asks for it, runs `clearOnOpen` lifecycle rules,
///    starts the lifecycle timer.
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
///   {'main': InMemoryBackend()},
///   defaultBucket: 'main',
/// );
/// await cellar.open();
/// ```
///
/// Both variants run the same [open] sequence — same lifecycle
/// initialization, same opening sweep, same xattr application. No
/// variant "skips" init.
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
/// See `docs/architecture.md` for the full model.
class Cellar {
  /// Standard constructor — the store this platform opens by default.
  ///
  /// For example, a folder under the application's support folder on a
  /// phone or desktop (or its cache folder for buckets with
  /// `lifecycle.purgeable: true`), and one database per bucket named
  /// `${name}__${bucket}` in a browser.
  Cellar({
    required this.name,
    Map<String, BucketConfig>? buckets,
    String defaultBucket = defaultBucketName,
    this.keyPrefix,
    this._encryption,
    this.onEvictionError,
    this.onNotice,
    this.trustedNow,
    this._roots,
    this.heldStoreWait = const Duration(seconds: 10),
  }) : _buckets = _resolveBuckets(buckets, defaultBucket),
       _defaultBucket = defaultBucket,
       _origin = _Origin.platform,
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
  /// gives it a `plaintextMaterializer` of their own. Without one, [materialize]
  /// makes the decrypted copy a handle of the bucket's own backend, in its
  /// handles folder, outside the bucket's objects.
  ///
  /// [onNotice] is the cellar's own notice callback, as in the standard
  /// constructor. A held store is waited for by the `heldStoreWait` of the
  /// caller's own backend, such as `IndexedDbBackend(heldStoreWait:)`. A notice a backend sends goes to the backend's own
  /// `onNotice`, given when you build it.
  Cellar.withBackends(
    Map<String, StorageBackend> backends, {
    required String defaultBucket,
    this.keyPrefix,
    this._encryption,
    Map<String, Lifecycle>? lifecycles,
    this.onEvictionError,
    this.onNotice,
    this.trustedNow,
  }) : name = null,
       _buckets = _bucketConfigsFor(backends, lifecycles),
       _defaultBucket = defaultBucket,
       _origin = _Origin.withBackends,
       _providedBackends = _validateBackends(backends, defaultBucket),
       _roots = null,
       heldStoreWait = null;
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

  /// Observer for lifecycle-eviction failures. Null = silent (failed
  /// victims still retry on the next tick). See [EvictionErrorCallback].
  final EvictionErrorCallback? onEvictionError;

  /// Hears, once for each bucket, that the store cannot coordinate with other
  /// instances on it: it has no file locks, or its page has no lock manager.
  /// Two instances on such a store can then delete what the other is reading
  /// or filling, and a total the lifecycle runner keeps is not exact. It also
  /// hears, once for each open, that the system may delete the store without
  /// asking (see [requestPersistence]). A callback that throws never fails an
  /// open or a write.
  final void Function(String message)? onNotice;

  /// The current time from a source the application trusts more than the
  /// device's clock, or null when it has none right now; null here leaves age
  /// deletions to the device's clock. With one, every age deletion — `maxAge`
  /// and the retention of a volume copy in flight — believes that source and
  /// never the device's clock: when it cannot answer, nothing new is deleted
  /// by age until it can, and a size limit still holds. The dates of your
  /// objects, the timers and the order of size eviction stay as they are.
  ///
  /// It protects against a clock that is wrong when cellar looks; it does not
  /// correct an object that was written while the clock was wrong, which
  /// carries the date it was given. Cellar never contacts a time service
  /// itself.
  final Future<DateTime?> Function()? trustedNow;

  /// Internal variant — which origin this cellar was constructed with.
  final _Origin _origin;

  /// Pre-built backends, for [Cellar.withBackends]. Null otherwise.
  final Map<String, StorageBackend>? _providedBackends;

  /// Where a store that keeps files may put them: the caller's roots for the
  /// default constructor. A store that keeps no files ignores them. Flutter
  /// apps get them resolved by `package:cellar_flutter`'s `openCellar`;
  /// servers and CLIs pass their configured directories.
  final StorageRoots? _roots;

  /// How long an open waits on a store that an older build holds before it
  /// gives up with a `StoreHeldError`; null for no limit. Another instance can
  /// hold a store closed, and the bound applies only then; a store that no
  /// other instance can hold never waits. The caller's own
  /// backends of [Cellar.withBackends] take their own bound.
  final Duration? heldStoreWait;

  /// The store reporter of each bucket, from the open that built its backend.
  final Map<String, StoreAccessReporter> _storeReporters = {};

  /// The subscription to each bucket's store changes. Dropped by [dispose].
  final Map<String, StreamSubscription<StoreAccess>> _storeWatches = {};

  /// The access each bucket's store last reported in a change.
  final Map<String, StoreAccess> _storeAccessByBucket = {};

  /// Broadcast sink for [storeAccessChanges]. Closed by [dispose].
  final StreamController<StoreAccess> _storeAccessChanges =
      StreamController<StoreAccess>.broadcast();

  /// The worst access announced last, so a change is announced once.
  StoreAccess _lastStoreAccess = StoreAccess.free;

  /// Bucket scopes built by [open]. Null before open, non-null after.
  Map<String, StorageScope>? _scopes;

  /// Raw backends (pre-encryption), built by [open]. Needed for
  /// `clearBucket` which bypasses `keyPrefix`.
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

  /// Completes in the first synchronous step of [dispose]: every wait of an
  /// [open] that runs ends there, and the open takes back what it built.
  final Completer<void> _disposeSignal = Completer<void>();

  /// The error every call that [dispose] ends throws, the same object for all.
  final StateError _disposedError = StateError('Cellar is disposed.');

  // ══════════════════════════════════════════════════════════════════════
  // OPEN / DISPOSE
  // ══════════════════════════════════════════════════════════════════════

  /// True once [open] has completed and before [dispose] has run.
  bool get isOpen => _opened && !_disposed;

  /// Set up backends, apply backup exclusion, run `clearOnOpen` lifecycle rules,
  /// load the saved record of each bucket that keeps one (see
  /// `Lifecycle.order`), and start the lifecycle timer.
  ///
  /// Idempotent — calling `open()` on an already-open cellar returns at once.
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
      trustedNow: trustedNow,
      onEvictionError: onEvictionError,
      onEvicted: (bucket, entry, reason) =>
          _announce(KeyChanged(bucket, entry.key)),
    );

    try {
      final built =
          <
            ({
              String bucket,
              BucketConfig config,
              StorageBackend backend,
              StorageScope scope,
            })
          >[];
      for (final entry in _buckets.entries) {
        final bucketName = entry.key;
        final cfg = entry.value;
        final purgeable = cfg.lifecycle?.purgeable ?? false;
        final placedInCacheRoot =
            _origin == _Origin.platform && _roots != null && purgeable;

        final raw = await _untilDisposed(
          _buildRawBackend(
            bucket: bucketName,
            purgeable: purgeable,
            excludeFromBackup: cfg.excludeFromBackup,
            durability: cfg.durability,
            checksum: cfg.checksum,
            verifyReads: cfg.verifyReads,
          ),
          onLate: _onLateBackend,
        );
        rawBackends[bucketName] = raw;
        _watchStore(bucketName, raw);

        var backend = raw;
        final enc = _encryption;
        StorageBackend? plaintext;
        if (enc != null) {
          plaintext = await _untilDisposed(
            _buildPlaintextBackend(bucketName),
            onLate: _onLateBackend,
          );
          if (plaintext != null) plaintextBackends.add(plaintext);
          backend = EncryptedBackend(
            inner: backend,
            encryptor: enc.encryptor,
            keyResolver: enc.keyResolver,
            encryptByDefault: enc.encryptByDefault,
            plaintextMaterializer: plaintext,
          );
        }
        final scope = scopes[bucketName] = StorageScope(
          backend,
          keyPrefix: keyPrefix,
          cacheRootBucket: placedInCacheRoot ? bucketName : null,
        );
        built.add((
          bucket: bucketName,
          config: cfg,
          backend: backend,
          scope: scope,
        ));
      }

      // Every store is asked for its open before any bucket is handed out, so
      // a hold on one store ends the open at its bound, whatever the order.
      await _untilDisposed(
        Future.wait<void>([
          for (final raw in rawBackends.values)
            raw.capabilities.storeAccess?.ready() ?? Future<void>.value(),
        ]),
      );

      for (final item in built) {
        // The encryption layer's opening step runs its rung and writes its
        // own mark before the bucket is handed out.
        if (item.backend case final EncryptedBackend encrypted) {
          await _untilDisposed(encrypted.openingDone);
        }

        if ((item.config.lifecycle?.enforceOnWrite ?? false) &&
            item.scope.storedBytes == null) {
          throw CapabilityMissingError(
            capability: 'storedBytes',
            backend: item.backend.runtimeType.toString(),
            needed:
                'Lifecycle.enforceOnWrite of bucket "${item.bucket}" needs the '
                'stored bytes of its objects, so there is something to '
                'enforce the limit on as writes happen',
          );
        }
        runner.register(item.bucket, item.scope, item.config.lifecycle);
      }

      // Scratch buckets clear before we hand out the cellar.
      await _untilDisposed(runner.runClearOnOpen());
      await _untilDisposed(runner.loadStates());
      if (_disposeSignal.isCompleted) throw _disposedError;
    } catch (error, stack) {
      await _abandonOpen(runner, [...rawBackends.values, ...plaintextBackends]);
      Error.throwWithStackTrace(error, stack);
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
          purgeable: _buckets[entry.key]!.lifecycle?.purgeable ?? false,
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

  /// [future] as [open] awaits it: its result, or the disposed cellar's error
  /// once [dispose] has run. A result that arrives after that goes to
  /// [onLate]; an error that arrives after it is dropped, never thrown to the
  /// zone.
  Future<T> _untilDisposed<T>(
    Future<T> future, {
    void Function(T value)? onLate,
  }) {
    if (_disposeSignal.isCompleted) {
      unawaited(
        future.then<void>(
          (value) => onLate?.call(value),
          onError: (Object error, StackTrace stack) {},
        ),
      );
      return Future<T>.error(_disposedError);
    }
    final result = Completer<T>();
    unawaited(
      future.then(
        (value) {
          if (result.isCompleted) {
            onLate?.call(value);
          } else {
            result.complete(value);
          }
        },
        onError: (Object error, StackTrace stack) {
          if (!result.isCompleted) result.completeError(error, stack);
        },
      ),
    );
    unawaited(
      _disposeSignal.future.then((_) {
        if (!result.isCompleted) result.completeError(_disposedError);
      }),
    );
    return result.future;
  }

  /// The hook for a backend an [open] built after the cellar was disposed:
  /// it is closed on arrival. A caller's backend (of [Cellar.withBackends])
  /// is never closed here.
  void Function(StorageBackend?)? get _onLateBackend =>
      _origin == _Origin.withBackends ? null : _disposeLate;

  static void _disposeLate(StorageBackend? backend) {
    backend?.dispose().ignore();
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
  /// The [changes] stream ends, and a listener gets its done event when it
  /// next runs; a listener that is paused does not hold dispose.
  ///
  /// Ownership rule: backends passed to [Cellar.withBackends] belong to
  /// the caller and are NOT disposed here — dispose them yourself when
  /// you're done with them.
  Future<void> dispose() => _disposing ??= _disposeOnce();

  Future<void> _disposeOnce() async {
    _disposeSignal.complete();
    for (final watch in _storeWatches.values) {
      unawaited(watch.cancel());
    }
    _storeWatches.clear();
    // An open that runs ends at the signal and disposes what it built; this
    // waits until those backends are disposed, never for the call the open was
    // held in.
    final opening = _opening;
    if (opening != null) {
      await opening.then<void>(
        (_) {},
        onError: (Object error, StackTrace stack) {},
      );
    }
    // A runner that cannot stop its pass throws after the backends below are
    // disposed: the cellar's own resources are released either way.
    Object? runnerError;
    StackTrace? runnerStack;
    try {
      await _lifecycleRunner?.dispose();
    } catch (error, stack) {
      runnerError = error;
      runnerStack = stack;
    }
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
    unawaited(_changes.close());
    unawaited(_storeAccessChanges.close());
    _storeReporters.clear();
    _storeAccessByBucket.clear();
    if (runnerError != null) {
      Error.throwWithStackTrace(runnerError, runnerStack!);
    }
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
  /// Events reach a listener in the order their calls returned, and a call
  /// that throws announces nothing, except a volume refusal on [deletePrefix]
  /// or [clearBucket], which announces its prefix before throwing.
  ///
  /// What an engine keeps in a volume belongs to the engine that holds it
  /// open, and a volume is no object, so nothing this cellar does to one
  /// is announced here. A prefix delete that carried volumes announces its
  /// prefix. The stream ends at [dispose], when a listener next runs.
  Stream<CellarChange> get changes => _changes.stream;

  /// The store access of this cellar: the worst of its buckets' accesses,
  /// superseded before held before free, read as it is now. Free before
  /// [open] and after [dispose].
  ///
  /// Another instance can hold a store closed; a store no other instance can
  /// hold stays free. Once it is [StoreAccess.supersededByNewerBuild], the app
  /// reloads the page to use the store again.
  StoreAccess get storeAccess {
    var worst = StoreAccess.free;
    for (final reporter in _storeReporters.values) {
      worst = worseAccess(worst, reporter.access);
    }
    return worst;
  }

  /// Each change of [storeAccess], as a broadcast stream of the worst value
  /// after the change. It ends at [dispose].
  Stream<StoreAccess> get storeAccessChanges => _storeAccessChanges.stream;

  /// Watches the store access of [raw], the backend of [bucket]. A second open
  /// of the bucket replaces the watch: the new one is listened to before the
  /// old one is dropped, so no change is missed. A watch that a listener keeps
  /// is an owner of the store's open, so the open is not cut short by it.
  void _watchStore(String bucket, StorageBackend raw) {
    final reporter = raw.capabilities.storeAccess;
    if (reporter == null || _disposeSignal.isCompleted) return;
    _storeReporters[bucket] = reporter;
    _storeAccessByBucket[bucket] = reporter.access;
    final old = _storeWatches[bucket];
    _storeWatches[bucket] = reporter.changes.listen((access) {
      _storeAccessByBucket[bucket] = access;
      _announceStoreAccess();
    });
    unawaited(old?.cancel());
    _announceStoreAccess();
  }

  /// Sends the worst access of the buckets to [storeAccessChanges], when it
  /// differs from the one sent last.
  void _announceStoreAccess() {
    var worst = StoreAccess.free;
    for (final access in _storeAccessByBucket.values) {
      worst = worseAccess(worst, access);
    }
    if (worst == _lastStoreAccess) return;
    _lastStoreAccess = worst;
    if (!_storeAccessChanges.isClosed) _storeAccessChanges.add(worst);
  }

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
  ///
  /// Not for: anything large, read in order; use readStream.
  /// Not for: anything large, read in several ranges.
  Future<Uint8List> read(String key, {String? bucket}) =>
      _scopeForRead(bucket, key).read(key);

  /// Stream the body at [key]. Constant memory; throws on missing key.
  ///
  /// Not for: seeking.
  Stream<List<int>> readStream(String key, {String? bucket}) =>
      _scopeForRead(bucket, key).readStream(key);

  /// Read a byte range from [key]. For chunked or encrypted objects,
  /// only the chunks overlapping the range are touched.
  ///
  /// Not for: several ranges that must agree.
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
  ///
  /// Not for: many objects collected at once; use list.
  /// Not for: many objects one by one; use walk.
  Future<ObjectInfo?> head(String key, {String? bucket}) =>
      _scopeFor(bucket).head(key);

  /// True if [key] exists in this bucket.
  ///
  /// Not for: the facts of the object; use head.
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
    await _scopeFor(bucket)
        .patchMetadata(key, set: set, remove: remove, ifMatch: ifMatch);
    _announce(KeyChanged(bucket ?? _defaultBucket, key));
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
  Future<void> delete(String key, {String? bucket, String? ifMatch}) async {
    await _scopeFor(bucket).delete(key, ifMatch: ifMatch);
    _announce(KeyChanged(bucket ?? _defaultBucket, key));
  }

  /// Delete every object whose key starts with [prefix] within the
  /// chosen bucket (honors [keyPrefix]), and then every volume under the same
  /// prefix. A volume that refuses (see [VolumeInUseError]) does not stop the
  /// rest: everything else is deleted, the prefix is announced, and then one
  /// error names the volumes that stayed.
  ///
  /// Not for: everything of a bucket; use clearBucket.
  Future<void> deletePrefix(String prefix, {String? bucket}) async {
    try {
      await _scopeFor(bucket).deletePrefix(prefix);
    } on VolumeInUseError catch (error, stack) {
      _announce(PrefixChanged(bucket ?? _defaultBucket, prefix));
      Error.throwWithStackTrace(error, stack);
    }
    _announce(PrefixChanged(bucket ?? _defaultBucket, prefix));
  }

  // ══════════════════════════════════════════════════════════════════════
  // LIST
  // ══════════════════════════════════════════════════════════════════════

  /// All objects in this bucket whose key starts with [prefix], with metadata,
  /// sorted by key (by UTF-16 code unit, as `String.compareTo` orders them) on
  /// every platform.
  ///
  /// Not for: a large bucket; use walk.
  Future<List<ObjectInfo>> list(String prefix, {String? bucket}) async {
    final infos = await _scopeFor(bucket).list(prefix);
    infos.sort((a, b) => a.key.compareTo(b.key));
    return infos;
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
  /// facts, or none of its metadata. The order is the store's own, fixed for
  /// each platform and not always key order; a page may hold fewer than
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
  }) =>
      _scopeFor(bucket)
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
  }) => _scopeFor(bucket).walk(prefix, withInfo: withInfo);

  /// Same as [list] but returns just the keys, sorted by UTF-16 code unit.
  ///
  /// Not for: a large bucket; use walk.
  Future<List<String>> listKeys(String prefix, {String? bucket}) async {
    final keys = await _scopeFor(bucket).listKeys(prefix);
    keys.sort((a, b) => a.compareTo(b));
    return keys;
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
  /// etag: it reads again when the source moves between the head and the end
  /// of the body, at most three times, and then throws
  /// [PreconditionFailedError] naming the key.
  ///
  /// With [ifAbsent] the copy lands only when [toKey] holds no object: an
  /// object already there, or one that appears before the copy commits,
  /// throws [PreconditionFailedError] naming [toKey] and leaves the
  /// destination and the source as they were.
  ///
  /// Not for: several keys as one step (no API; a README pattern).
  Future<void> copy(
    String fromKey,
    String toKey, {
    String? bucket,
    String? toBucket,
    bool ifAbsent = false,
  }) async {
    final from = bucket ?? _defaultBucket;
    final to = toBucket ?? from;
    if (to == from && !ifAbsent) {
      await _scopeFor(from).copy(fromKey, toKey);
    } else {
      await _copyAcrossBuckets(
        fromBucket: from,
        fromKey: fromKey,
        toBucket: to,
        toKey: toKey,
        ifAbsent: ifAbsent,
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
  /// With [ifAbsent] the move happens only when [toKey] holds no object: an
  /// object already there, or one that appears before the copy commits,
  /// throws [PreconditionFailedError] naming [toKey] and leaves the
  /// destination and the source as they were.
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
  }) async {
    final from = bucket ?? _defaultBucket;
    final to = toBucket ?? from;
    if (to == from) {
      if (!ifAbsent) {
        await _scopeFor(from).move(fromKey, toKey);
        if (fromKey == toKey) return;
      } else {
        final etag = await _copyAcrossBuckets(
          fromBucket: from,
          fromKey: fromKey,
          toBucket: to,
          toKey: toKey,
          ifAbsent: true,
        );
        await _scopeFor(from).delete(fromKey, ifMatch: etag);
      }
    } else {
      final etag = await _copyAcrossBuckets(
        fromBucket: from,
        fromKey: fromKey,
        toBucket: to,
        toKey: toKey,
        ifAbsent: ifAbsent,
      );
      await _scopeFor(from).delete(fromKey, ifMatch: etag);
    }
    _announce(KeyChanged(from, fromKey));
    _announce(KeyChanged(to, toKey));
  }

  /// How many times a cross-bucket copy reads again when the source moves
  /// between the head that named its version and the end of its body.
  static const int _copyAcrossBucketsAttempts = 3;

  /// The copy itself, without announcing it. Bulk callers announce one
  /// prefix change for the whole run instead of one event per key. Answers
  /// the etag of the version it read, or null on a backend that keeps none.
  ///
  /// The body and the metadata come from one version of the source: the head
  /// that names the metadata carries the etag the body is checked against at
  /// its end. A source that changed meanwhile is read again, at most
  /// [_copyAcrossBucketsAttempts] times, and then fails with
  /// [PreconditionFailedError] naming the key. With [ifAbsent] the
  /// destination is written only when [toKey] holds no object: one that is
  /// there, or that appears before the commit, fails with
  /// [PreconditionFailedError] naming [toKey].
  Future<String?> _copyAcrossBuckets({
    required String fromBucket,
    required String fromKey,
    required String toBucket,
    required String toKey,
    bool ifAbsent = false,
  }) async {
    final src = _scopeFor(fromBucket);
    final dst = _scopeFor(toBucket);
    if (ifAbsent && !dst.backend.capabilities.conditions) {
      throw conditionsMissing(toKey, dst.backend.runtimeType.toString());
    }
    String? expected;
    String? actual;
    String? destEtag;
    for (var attempt = 0; attempt < _copyAcrossBucketsAttempts; attempt++) {
      final head = await src.head(fromKey);
      if (head == null) throw ObjectNotFoundError(fromKey);
      if (ifAbsent && attempt == 0) {
        final existing = await dst.head(toKey);
        if (existing != null) {
          throw PreconditionFailedError(
            toKey,
            expected: null,
            actual: existing.etag,
          );
        }
      }
      final etag = head.etag;
      await dst.writeStream(
        toKey,
        src.readStream(fromKey),
        WriteOptions(
          contentType: head.contentType,
          metadata: head.metadata,
          ifAbsent: ifAbsent && attempt == 0,
          ifMatch: ifAbsent && attempt > 0 ? destEtag : null,
        ),
      );
      if (etag == null) return null;
      final after = await src.head(fromKey);
      if (after != null && after.etag == etag) return etag;
      expected = etag;
      actual = after?.etag;
      if (ifAbsent) destEtag = (await dst.head(toKey))?.etag;
    }
    throw PreconditionFailedError(fromKey, expected: expected, actual: actual);
  }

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
  Future<void> copyPrefix(
    String fromPrefix,
    String toPrefix, {
    String? bucket,
    String? toBucket,
  }) async {
    final from = bucket ?? _defaultBucket;
    final to = toBucket ?? from;
    final src = _scopeFor(from);
    final dst = _scopeFor(to);
    await _refuseVolumesInto(src, dst, fromPrefix);
    final keys = await src.listKeys(fromPrefix);
    // Every target is checked before the first object is copied.
    for (final key in keys) {
      await dst.checkCreatable('$toPrefix${key.substring(fromPrefix.length)}');
    }
    await _checkVolumeTargets(src, dst, fromPrefix, toPrefix);
    for (final key in keys) {
      final target = '$toPrefix${key.substring(fromPrefix.length)}';
      if (to == from) {
        await src.copy(key, target);
      } else {
        await _copyAcrossBuckets(
          fromBucket: from,
          fromKey: key,
          toBucket: to,
          toKey: target,
        );
      }
    }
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
    _announce(PrefixChanged(to, toPrefix));
    if (refused.isNotEmpty) throw VolumeInUseError(refused);
  }

  /// Move every object under [fromPrefix] in [bucket] to [toPrefix] in
  /// [toBucket], each landing at `toPrefix + rest` where `rest` is the key
  /// past [fromPrefix], and then every volume under the same prefix the same
  /// way. A null [toBucket], or the bucket the objects are in, moves inside
  /// one bucket.
  ///
  /// Inside one bucket, where the bucket's backend offers its mover
  /// (`BackendCapabilities.mover`), each object is moved by the store in one
  /// step and costs no copy of its bytes. Anywhere else — another bucket, or
  /// a backend without a mover — each object is copied and its source is
  /// deleted with `ifMatch` on the etag the copy read, so a write that lands
  /// on the source meanwhile is never lost: that object stays at its source
  /// with the new version and the copy holds the version before it. A volume
  /// that refuses (see [VolumeInUseError]) does not stop the rest, and one
  /// error names those that were not moved.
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
  }) async {
    final from = bucket ?? _defaultBucket;
    final to = toBucket ?? from;
    final src = _scopeFor(from);
    final dst = _scopeFor(to);
    await _refuseVolumesInto(src, dst, fromPrefix);
    final keys = await src.listKeys(fromPrefix);
    final sameBucket = to == from;
    if (sameBucket && fromPrefix == toPrefix) return;
    // Every target is checked before the first object is moved.
    for (final key in keys) {
      await dst.checkCreatable('$toPrefix${key.substring(fromPrefix.length)}');
    }
    await _checkVolumeTargets(src, dst, fromPrefix, toPrefix);
    final mover = src.backend.capabilities.mover;
    for (final key in keys) {
      final target = '$toPrefix${key.substring(fromPrefix.length)}';
      if (sameBucket) {
        if (mover != null) {
          await src.move(key, target);
          continue;
        }
        final etag = (await src.head(key))?.etag;
        await src.copy(key, target);
        await src.delete(key, ifMatch: etag);
      } else {
        final etag = await _copyAcrossBuckets(
          fromBucket: from,
          fromKey: key,
          toBucket: to,
          toKey: target,
        );
        await src.delete(key, ifMatch: etag);
      }
    }
    final refused = <String>[];
    if (src.backend.capabilities.volumes != null) {
      for (final key in await src.volumeKeys(fromPrefix)) {
        try {
          await src.moveVolumeToScope(
            key,
            dst,
            '$toPrefix${key.substring(fromPrefix.length)}',
          );
        } on VolumeInUseError catch (error) {
          refused.addAll(error.keys);
        }
      }
    }
    _announce(PrefixChanged(from, fromPrefix));
    _announce(PrefixChanged(to, toPrefix));
    if (refused.isNotEmpty) throw VolumeInUseError(refused);
  }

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
  /// A backend without `capabilities.clearer` deletes its objects and the
  /// volumes it knows, and leaves anything else in its reserved space as it
  /// is: a declared answer to the capability's absence.
  Future<void> clearBucket(String bucket) async {
    final raw = _requireBucket(bucket);
    try {
      await clearStore(raw);
    } on VolumeInUseError catch (error, stack) {
      _announce(PrefixChanged(bucket, ''));
      Error.throwWithStackTrace(error, stack);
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
    await _refuseVolumesInto(src, _scopeFor(toBucket), '');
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
  /// engine in the form its store can host. See [Volumes] for the contract.
  ///
  /// Throws [CapabilityMissingError] from every call on a bucket whose
  /// backend has no substrate an engine can open in place (an in-memory
  /// backend, a remote store).
  late final Volumes volumes = Volumes(_scopeFor);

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
  Future<MaterializedObject> materialize(
    String key, {
    String? bucket,
    bool decrypt = true,
    bool privateCopy = false,
  }) => _scopeForRead(
    bucket,
    key,
  ).materialize(key, decrypt: decrypt, privateCopy: privateCopy);

  // ══════════════════════════════════════════════════════════════════════
  // LIFECYCLE
  // ══════════════════════════════════════════════════════════════════════

  /// Run a lifecycle pass now instead of waiting for the next timer tick —
  /// e.g. after a bulk import that blew past a cache cap. Completes when the
  /// pass has ended, and throws what made it fail.
  ///
  /// With no [bucket], runs a pass for every bucket that has a `maxAge` or
  /// `maxBytes`, one after another, and returns at once when none has. A bucket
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
  ///
  /// Not for: free space on the device (not cellar's).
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
    final scope = _scopeFor(bucket);
    final permission = scope.persistence;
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
    final scope = _scopeFor(bucket);
    final permission = scope.persistence;
    if (permission == null) return Future.value(StoragePersistence.unknown);
    return permission.request();
  }

  /// Checks the target of every volume under [fromPrefix] before the first
  /// object of the prefix moves: the volumes are copied after the objects, so
  /// a target too long for the key limit must be found first.
  Future<void> _checkVolumeTargets(
    StorageScope src,
    StorageScope dst,
    String fromPrefix,
    String toPrefix,
  ) async {
    if (src.backend.capabilities.volumes == null) return;
    for (final key in await src.volumeKeys(fromPrefix)) {
      await dst.checkCreatable('$toPrefix${key.substring(fromPrefix.length)}');
    }
  }

  /// Refuses a copy or a move that would bring volumes from [src] into [dst]
  /// before any object moves: a bucket under the cache root takes no volume.
  Future<void> _refuseVolumesInto(
    StorageScope src,
    StorageScope dst,
    String prefix,
  ) async {
    if (src.backend.capabilities.volumes == null) return;
    if ((await src.volumeKeys(prefix)).isNotEmpty) dst.refuseVolume();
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
  /// on origin: platform-default or caller-supplied.
  Future<StorageBackend> _buildRawBackend({
    required String bucket,
    required bool purgeable,
    required bool excludeFromBackup,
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
          purgeable: purgeable,
          excludeFromBackup: excludeFromBackup,
          durability: durability,
          checksum: checksum,
          verifyReads: verifyReads,
          roots: _roots,
          onNotice: onNotice,
          heldStoreWait: heldStoreWait,
        );
      case _Origin.withBackends:
        return _providedBackends![bucket]!;
    }
  }

  /// Build the store an encrypted bucket decrypts into for `materialize`,
  /// outside the bucket: under the purgeable root for the platform origin.
  /// Null for [Cellar.withBackends], where the caller builds the encryption
  /// layer's cache, and where the platform has no such store.
  Future<StorageBackend?> _buildPlaintextBackend(String bucket) {
    final String root;
    switch (_origin) {
      case _Origin.platform:
        final roots = _roots;
        if (roots == null) return Future.value();
        root = '${roots.purgeable}/$name';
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

/// Completes when the passes [Cellar.open] started have ended. Only the
/// tests call it, through this library's src path.
@visibleForTesting
Future<void> cellarOpenPassesIdle(Cellar cellar) {
  final runner = cellar._lifecycleRunner;
  return runner == null
      ? Future<void>.value()
      : lifecycleRunnerOpenPassesIdle(runner);
}

/// Internal — which constructor a [Cellar] was made with.
enum _Origin { platform, withBackends }
