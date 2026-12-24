import 'dart:async';

import 'package:cellar/src/contract/storage_backend.dart';
import 'package:cellar/src/contract/store_access.dart';

/// What other builds of the application do with the stores of the buckets.
final class StoreAccessWatch {
  /// Made once by the backend, after the parts it works with.
  StoreAccessWatch({required this._disposeSignal});
  final Completer<void> _disposeSignal;

  /// The store reporter of each bucket, from the open that built its backend.
  final Map<String, StoreAccessReporter> reporters = {};

  /// The subscription to each bucket's store changes. Dropped by `dispose`.
  final Map<String, StreamSubscription<StoreAccess>> watches = {};

  /// The access each bucket's store last reported in a change.
  final Map<String, StoreAccess> byBucket = {};

  /// Broadcast sink for `storeAccessChanges`. Closed by `dispose`.
  final StreamController<StoreAccess> controller =
      StreamController<StoreAccess>.broadcast();

  /// The worst access announced last, so a change is announced once.
  StoreAccess _lastStoreAccess = StoreAccess.free;

  /// What `Cellar.storeAccess` does.
  StoreAccess get storeAccess {
    var worst = StoreAccess.free;
    for (final reporter in reporters.values) {
      worst = worseAccess(worst, reporter.access);
    }
    return worst;
  }

  /// Watches the store access of [raw], the backend of [bucket]. A second open
  /// of the bucket replaces the watch: the new one is listened to before the
  /// old one is dropped, so no change is missed. A watch that a listener keeps
  /// is an owner of the store's open, so the open is not cut short by it.
  void watch(String bucket, StorageBackend raw) {
    final reporter = raw.capabilities.storeAccess;
    if (reporter == null || _disposeSignal.isCompleted) return;
    reporters[bucket] = reporter;
    byBucket[bucket] = reporter.access;
    final old = watches[bucket];
    watches[bucket] = reporter.changes.listen((access) {
      byBucket[bucket] = access;
      _announceStoreAccess();
    });
    unawaited(old?.cancel());
    _announceStoreAccess();
  }

  /// Sends the worst access of the buckets to `storeAccessChanges`, when it
  /// differs from the one sent last.
  void _announceStoreAccess() {
    var worst = StoreAccess.free;
    for (final access in byBucket.values) {
      worst = worseAccess(worst, access);
    }
    if (worst == _lastStoreAccess) return;
    _lastStoreAccess = worst;
    if (!controller.isClosed) controller.add(worst);
  }
}
