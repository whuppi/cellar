import 'package:cellar/src/core/storage_persistence.dart';

/// Whether a storage meant to last may be deleted by the system on its own:
/// true at the first entry outside the cache root whose permission answers
/// [StoragePersistence.bestEffort]. An entry in the cache root is never
/// asked; an entry without a permission, and one whose `state` throws,
/// counts as not known.
Future<bool> lastingStorageIsBestEffort(
  Iterable<({bool inCacheRoot, PersistencePermission? permission})> buckets,
) async {
  for (final (:inCacheRoot, :permission) in buckets) {
    if (inCacheRoot || permission == null) continue;
    try {
      if (await permission.state() == StoragePersistence.bestEffort) {
        return true;
      }
    } catch (_) {
      // A backend of your own may throw; its answer is then not known.
    }
  }
  return false;
}
