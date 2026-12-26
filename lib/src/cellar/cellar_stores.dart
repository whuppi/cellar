import 'dart:async';

import 'package:cellar/src/contract/storage_notice.dart';
import 'package:cellar/src/encryption/encryption_mode.dart';
import 'package:cellar/src/cellar/bucket_config.dart';
import 'package:cellar/src/cellar/cellar_assembly.dart';
import 'package:cellar/src/cellar/cellar_change.dart';
import 'package:cellar/src/decorators/encrypted/cellar_encryption.dart';
import 'package:cellar/src/cellar/cellar_origin.dart';
import 'package:cellar/src/cellar/lifecycle/lifecycle.dart';
import 'package:cellar/src/cellar/lifecycle/lifecycle_failure.dart';
import 'package:cellar/src/cellar/lifecycle/lifecycle_runner.dart';
import 'package:cellar/src/cellar/locked_backend.dart';
import 'package:cellar/src/cellar/persistence_notice.dart';
import 'package:cellar/src/cellar/storage_roots.dart';
import 'package:cellar/src/cellar/storage_scope.dart';
import 'package:cellar/src/cellar/store_access_watch.dart';
import 'package:cellar/src/contract/capabilities/object_materializer.dart';
import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/contract/storage_backend.dart';
import 'package:cellar/src/decorators/encrypted/encrypted_backend.dart';
import 'package:cellar/src/foundation/callbacks.dart';
import 'package:cellar/src/foundation/event_loop/event_loop.dart';

/// The opened buckets of a cellar: how they are opened, asked for by name, and
/// disposed.
final class CellarStores {
  /// Made once by `Cellar`, after the parts it works with.
  CellarStores({
    required this._buckets,
    required this.trustedNow,
    required this.onLifecycleError,
    required this._origin,
    required this._roots,
    required this._assembly,
    required this._accessWatch,
    required this._encryption,
    required this.keyPrefix,
    required this._disposeSignal,
    required this.onNotice,
    required this._defaultBucket,
  });
  final Map<String, BucketConfig> _buckets;

  /// The time deletions may believe, or null for the device's.
  final Future<DateTime?> Function()? trustedNow;

  /// Hears what a pass or a save could not do.
  final void Function(LifecycleFailure failure)? onLifecycleError;
  final CellarOrigin _origin;
  final StorageRoots? _roots;
  final CellarAssembly _assembly;
  final StoreAccessWatch _accessWatch;
  final CellarEncryption? _encryption;

  /// The prefix every key of the cellar is stored under, or null.
  final String? keyPrefix;
  final Completer<void> _disposeSignal;

  /// Hears what the app should know and no operation fails for.
  final void Function(StorageNotice notice)? onNotice;
  final String _defaultBucket;

  /// Bucket scopes built by [open]. Null before open and after dispose.
  Map<String, StorageScope>? _scopes;

  /// Raw backends (pre-encryption), built by [open]. Kept for [dispose], which
  /// disposes those the cellar built.
  Map<String, StorageBackend>? _rawBackends;

  /// The stores encrypted buckets decrypt into for `materialize`, built by
  /// [open] and disposed with the raw backends.
  List<StorageBackend> _plaintextBackends = const [];

  /// Every layer [open] put over a backend. Each is the cellar's own, also over
  /// a caller's backend, and [dispose] disposes them before what is below: the
  /// encryption layer holds keys until then.
  List<StorageBackend> _layers = const [];

  /// Lifecycle runner, made by [open] whether a bucket has rules or not. Null
  /// before open.
  LifecycleRunner? runner;

  /// Broadcast sink for [changes]. Closed by [dispose].
  final StreamController<CellarChange> _changes =
      StreamController<CellarChange>.broadcast();

  bool _opened = false;

  /// Set in the first synchronous step of [dispose], and never unset: from then
  /// on the cellar is closed, and every call that needs it open throws a
  /// [StateError].
  bool _closing = false;

  /// The dispose in flight or done, shared by every [dispose] call.
  Future<void>? _disposing;

  /// In-flight [open] call, shared by concurrent callers so backends and
  /// the lifecycle timer are only ever built once. Reset when it ends, so a
  /// failed open can be retried.
  Future<void>? _opening;

  /// The error every call that [dispose] ends throws, the same object for all.
  final StateError _disposedError = StateError('Cellar is disposed.');

  /// What `Cellar.isOpen` does.
  bool get isOpen => _opened && !_closing;

  /// What `Cellar.open` does.
  Future<void> open() async {
    if (_closing) {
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
      CellarAssembly.checkLifecycle(entry.key, entry.value.lifecycle);
    }
    final rawBackends = <String, StorageBackend>{};
    final plaintextBackends = <StorageBackend>[];
    final layers = <StorageBackend>[];
    final plaintextInStore = <String>[];
    final scopes = <String, StorageScope>{};
    final runner = LifecycleRunner(
      trustedNow: trustedNow,
      onLifecycleError: onLifecycleError,
      onEvicted: (eviction) =>
          announce(KeyChanged(eviction.bucket, eviction.entry.key)),
    );

    try {
      final built =
          <
            ({
              String bucket,
              BucketConfig config,
              StorageBackend backend,
              String? purgeableBucket,
            })
          >[];
      for (final entry in _buckets.entries) {
        final bucketName = entry.key;
        final cfg = entry.value;
        final purgeable = cfg.lifecycle?.purgeable ?? false;
        final placedInCacheRoot =
            _origin == CellarOrigin.platform && _roots != null && purgeable;

        final raw = await _untilDisposed(
          _assembly.buildRawBackend(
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
        _accessWatch.watch(bucketName, raw);

        var backend = raw;
        final enc = _encryption;
        StorageBackend? plaintext;
        if (enc != null && cfg.encryptionMode != EncryptionMode.none) {
          plaintext = await _untilDisposed(
            _assembly.buildPlaintextBackend(bucketName),
            onLate: _onLateBackend,
          );
          if (plaintext != null) plaintextBackends.add(plaintext);
          backend = EncryptedBackend(
            inner: backend,
            bucket: bucketName,
            encryption: enc,
            mode: cfg.encryptionMode,
            plaintextStore: plaintext,
          );
          layers.add(backend);
        }
        if (CellarAssembly.encryptionLayerIn(backend)?.capabilities.materializer
            is StoreFolderMaterializer) {
          plaintextInStore.add(bucketName);
        }
        built.add((
          bucket: bucketName,
          config: cfg,
          backend: backend,
          purgeableBucket: placedInCacheRoot ? bucketName : null,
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
        var backend = item.backend;
        if (backend case final EncryptedBackend encrypted) {
          await _untilDisposed(encrypted.openingDone);
        } else {
          // No encryption: the encrypted objects an earlier open left are never
          // read as content.
          backend = await _untilDisposed(
            LockedBackend.over(
              backend,
              bucket: item.bucket,
              onNotice: onNotice,
              sealsOthers: _encryption != null,
            ),
          );
          if (!identical(backend, item.backend)) layers.add(backend);
        }
        final scope = scopes[item.bucket] = switch (item.purgeableBucket) {
          null => StorageScope(backend, keyPrefix: keyPrefix),
          final bucket => StorageScope.purgeable(
            backend,
            bucket: bucket,
            keyPrefix: keyPrefix,
          ),
        };

        if ((item.config.lifecycle?.enforceOnWrite ?? false) &&
            scope.storedBytes == null) {
          throw CapabilityMissingError(
            capability: 'storedBytes',
            backend: LockedBackend.nameOf(item.backend),
            needed:
                'Lifecycle.enforceOnWrite of bucket "${item.bucket}" needs the '
                'stored bytes of its objects, so there is something to '
                'enforce the limit on as writes happen',
          );
        }
        runner.register(item.bucket, scope, item.config.lifecycle);
      }

      // Scratch buckets clear before we hand out the cellar.
      await _untilDisposed(runner.runClearOnOpen());
      await _untilDisposed(runner.loadStates());
      if (_disposeSignal.isCompleted) throw _disposedError;
    } catch (error, stack) {
      await _abandonOpen(runner, layers, [
        ...rawBackends.values,
        ...plaintextBackends,
      ]);
      Error.throwWithStackTrace(error, stack);
    }

    _rawBackends = rawBackends;
    _plaintextBackends = plaintextBackends;
    _layers = layers;
    _scopes = scopes;
    this.runner = runner;
    _opened = true;
    _noticeUndatedAge();
    _noticePlaintextInStore(plaintextInStore);
    // The permission may be of a backend of the caller's own. An answer is told
    // before the open returns; one that takes longer than the wait, or that a
    // dispose overtakes, is left to come and holds neither.
    final noticing = _noticing = _noticeBestEffort();
    await Future.any([noticing, _disposeSignal.future])
        .timeout(_noticeWait, onTimeout: () {});
  }

  /// How long an open waits for the answer that [_noticeBestEffort] asks for.
  static const Duration _noticeWait = Duration(seconds: 1);

  /// The notice [_noticeBestEffort] may still tell; null before an open.
  Future<void>? _noticing;

  /// Tells [onNotice], once for each bucket, of a `maxAge` that cannot reach
  /// every object: with a [trustedNow] an object ages from its stamp alone, and
  /// a backend that keeps none leaves an object that was written without one
  /// undated for good.
  void _noticeUndatedAge() {
    final notice = onNotice;
    if (notice == null || trustedNow == null) return;
    for (final MapEntry(key: bucket, value: scope) in _scopes!.entries) {
      if (_buckets[bucket]!.lifecycle?.maxAge == null) continue;
      if (scope.backend.capabilities.ageStamps != null) continue;
      tell(
        () => notice(
          StorageNotice(
            'The maxAge of bucket "$bucket" cannot delete every object: with a '
            'trustedNow it needs age stamps, and the backend of this bucket '
            'keeps none (BackendCapabilities.ageStamps).',
            bucket: bucket,
          ),
        ),
      );
    }
  }

  /// Tells [onNotice], once for each of [buckets], that `materialize` puts the
  /// decrypted files of an encrypted bucket into the folder of its store: a
  /// backup or a program that takes the folder takes them too.
  void _noticePlaintextInStore(List<String> buckets) {
    final notice = onNotice;
    if (notice == null) return;
    for (final bucket in buckets) {
      tell(
        () => notice(
          StorageNotice(
            'Cellar.materialize of the encrypted bucket "$bucket" writes the '
            'decrypted file into the folder of the bucket itself, since it was '
            'given no other store for it. The file is there until its '
            'handle is disposed, and after a crash until the next open. To '
            'keep it out of the bucket, build the bucket as an '
            'EncryptedBackend with a plaintextStore.',
            bucket: bucket,
          ),
        ),
      );
    }
  }

  /// Tells [onNotice], once, that the system may delete the storage on its
  /// own, when a bucket meant to last (no lifecycle, or one outside the cache
  /// root) lives where it may. A notice that throws goes to the zone once; it
  /// never fails an open. An answer that comes after the open, or during the
  /// dispose, is told when it comes; none is told once the dispose has ended.
  Future<void> _noticeBestEffort() async {
    final notice = onNotice;
    if (notice == null) return;
    final buckets = [
      for (final entry in _scopes!.entries)
        (
          purgeable: _buckets[entry.key]!.lifecycle?.purgeable ?? false,
          permission: entry.value.backend.capabilities.persistence,
        ),
    ];
    if (!await lastingStorageIsBestEffort(buckets) || _scopes == null) return;
    tell(
      () => notice(
        StorageNotice(
          'The system may delete the storage of this cellar without asking, '
          'to free space: nothing marks it persistent yet. Call '
          'Cellar.requestPersistence from a user action, at the moment the '
          'user saves something they would not want to lose.',
        ),
      ),
    );
  }

  /// Undoes a failed [open]: stops the runner and disposes the backends this
  /// cellar built (never ones given to `Cellar.withBackends`), so the cellar
  /// is as it was and [open] can run again. A failure here is dropped: the
  /// error that failed the open is the one the caller gets.
  Future<void> _abandonOpen(
    LifecycleRunner runner,
    Iterable<StorageBackend> layers,
    Iterable<StorageBackend> built,
  ) async {
    try {
      await runner.dispose();
    } catch (_) {
      // Dropped, as the doc says: the open's own error is reported.
    }
    for (final backend in [
      ...layers,
      if (_origin != CellarOrigin.withBackends) ...built,
    ]) {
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
  /// it is closed on arrival. A caller's backend (of `Cellar.withBackends`)
  /// is never closed here.
  void Function(StorageBackend?)? get _onLateBackend =>
      _origin == CellarOrigin.withBackends ? null : _disposeLate;

  static void _disposeLate(StorageBackend? backend) {
    backend?.dispose().ignore();
  }

  /// What `Cellar.dispose` does.
  Future<void> dispose() => _disposing ??= _disposeOnce();

  Future<void> _disposeOnce() async {
    _closing = true;
    _disposeSignal.complete();
    for (final watch in _accessWatch.watches.values) {
      unawaited(watch.cancel());
    }
    _accessWatch.watches.clear();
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
    // Every step runs whatever the others did, and the first error is thrown
    // once the cellar's own resources are released. A runner that cannot stop
    // its pass is the first step, so its error is the first one.
    Object? firstError;
    StackTrace? firstStack;
    Future<void> step(Future<void> Function() close) async {
      try {
        await close();
      } catch (error, stack) {
        firstError ??= error;
        firstStack ??= stack;
      }
    }

    try {
      await step(() async {
        await runner?.dispose();
      });
      for (final layer in _layers) {
        await step(layer.dispose);
      }
      if (_origin != CellarOrigin.withBackends) {
        for (final backend
            in _rawBackends?.values ?? const <StorageBackend>[]) {
          await step(backend.dispose);
        }
        for (final backend in _plaintextBackends) {
          await step(backend.dispose);
        }
      }
      // An answer that has come is told before the dispose ends; one that has
      // not is not waited for.
      if (_noticing case final noticing?) {
        await Future.any([noticing, eventLoopTurn()]);
      }
    } finally {
      _scopes = null;
      _rawBackends = null;
      _plaintextBackends = const [];
      _layers = const [];
      unawaited(_changes.close());
      unawaited(_accessWatch.controller.close());
      _accessWatch.reporters.clear();
      _accessWatch.byBucket.clear();
    }
    if (firstError != null) {
      Error.throwWithStackTrace(firstError!, firstStack!);
    }
  }

  /// What `Cellar.changes` does.
  Stream<CellarChange> get changes => _changes.stream;

  /// The lifecycle of [bucket]; null when it has none. Throws
  /// [ArgumentError] for a name that is not a bucket.
  Lifecycle? lifecycleOf(String bucket) {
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

  /// Put a change on [changes] unless the cellar is already disposed.
  void announce(CellarChange change) {
    if (_changes.isClosed) return;
    _changes.add(change);
  }

  /// The scope of [bucket], or of the default one.
  StorageScope scopeFor(String? bucket) {
    assertOpen();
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
  StorageScope scopeForRead(String? bucket, String key) {
    final scope = scopeFor(bucket);
    runner!.noteRead(bucket ?? _defaultBucket, key);
    return scope;
  }

  /// Throws a [StateError] unless the cellar is open.
  void assertOpen() {
    if (!_opened) {
      throw StateError(
        'Cellar not opened. Call `await cellar.open()` before using it.',
      );
    }
    if (_closing) {
      throw StateError('Cellar is disposed.');
    }
  }
}
