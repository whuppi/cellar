import 'package:cellar/src/core/storage_persistence.dart';

/// The persistence of a browser origin, from the two calls of the Storage API
/// (`navigator.storage.persisted()` and `persist()`).
///
/// `persisted` is null when the browser has no Storage API (a page that is not
/// a secure context, an old browser). `persist` is null where only a window
/// has it: a worker can read the state and cannot ask. Nothing is kept: every
/// call asks again, since the user can revoke a grant. A function that throws
/// or whose future fails (an opaque origin rejects) makes the answer
/// [StoragePersistence.unknown].
///
/// This class holds no browser type, so it runs on the VM.
final class BrowserPersistence implements PersistencePermission {
  /// Persistence over the two Storage API calls, each null when missing.
  const BrowserPersistence({
    required Future<bool> Function()? persisted,
    required Future<bool> Function()? persist,
  }) : _persisted = persisted,
       _persist = persist;

  final Future<bool> Function()? _persisted;
  final Future<bool> Function()? _persist;

  @override
  Future<StoragePersistence> state() async {
    final persisted = _persisted;
    if (persisted == null) return StoragePersistence.unknown;
    try {
      return await persisted()
          ? StoragePersistence.persistent
          : StoragePersistence.bestEffort;
    } catch (_) {
      return StoragePersistence.unknown;
    }
  }

  @override
  Future<StoragePersistence> request() async {
    final persisted = _persisted;
    if (persisted == null) return StoragePersistence.unknown;
    try {
      if (await persisted()) return StoragePersistence.persistent;
      final persist = _persist;
      if (persist == null) return StoragePersistence.bestEffort;
      return await persist()
          ? StoragePersistence.persistent
          : StoragePersistence.bestEffort;
    } catch (_) {
      return StoragePersistence.unknown;
    }
  }
}
