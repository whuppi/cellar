import 'package:cellar/src/backends/indexed_db/indexed_db_backend.dart';
import 'package:cellar/src/cellar/storage_roots.dart';
import 'package:cellar/src/contract/durability.dart';
import 'package:cellar/src/contract/storage_backend.dart';
import 'package:cellar/src/foundation/callbacks.dart';

/// Create a web (IndexedDB) [StorageBackend] for one bucket.
///
/// Each bucket gets its own IndexedDB database named `{name}__{bucket}`,
/// so the browser tracks buckets as separate storage units. (Note:
/// `Cellar.clearBucket` currently clears records via `deletePrefix('')`
/// rather than `indexedDB.deleteDatabase` — same end state, done through
/// the backend interface.)
///
/// `purgeable` is accepted for API uniformity with native but is a no-op
/// on web — IndexedDB quota is origin-wide, not per-DB.
/// `excludeFromBackup` cannot be honoured on web: no call a page makes keeps a
/// site's storage out of the device backup. Apple does not say whether website
/// storage is in it: its iCloud Backup page says "Any data on your device that
/// isn't synced regularly will be stored in your iCloud Backup"
/// (support.apple.com/en-in/108770) and lists app data for the apps you have
/// downloaded, without naming a site's storage either way. So `onNotice` says,
/// once when the bucket asks for it, that the system may back it up.
/// `durability` is the durability hint of every write transaction.
/// `checksum` and `verifyReads` are as in `BucketConfig`.
/// `onNotice` hears, once, that the page has no Web Locks, so other tabs on
/// the bucket's database are not coordinated with this one.
Future<StorageBackend> initBackendForBucket({
  required String name,
  required String bucket,
  required bool purgeable,
  bool excludeFromBackup = false,
  Durability durability = Durability.relaxed,
  bool checksum = false,
  bool verifyReads = false,
  StorageRoots? roots,
  void Function(String message)? onNotice,
  Duration? heldStoreWait,
}) async {
  if (excludeFromBackup) {
    tell(
      () => onNotice?.call(
        'cellar: a browser cannot keep the bucket ${name}__$bucket out of the '
        'device backup, so the system may back it up',
      ),
    );
  }
  return IndexedDbBackend(
    databaseName: '${name}__$bucket',
    durability: durability,
    checksum: checksum,
    verifyReads: verifyReads,
    onNotice: onNotice,
    heldStoreWait: heldStoreWait,
  );
}

/// The store an encrypted bucket decrypts into for `materialize`: none on
/// the web, so it keeps today's path (the plaintext goes into the bucket's
/// own database) until the web handle is rebuilt.
Future<StorageBackend?> initPlaintextBackend({
  required String root,
  required String bucket,
  void Function(String message)? onNotice,
}) async => null;

/// Return a platform-default [StorageBackend] suitable for consumers
/// that need a bare local backend with no buckets — e.g. as the
/// local-cache layer of a custom remote-backend composition.
///
/// On web this is an [IndexedDbBackend] named [name]. [onNotice] is as in
/// [initBackendForBucket].
Future<StorageBackend> initDefaultBackend({
  required String name,
  StorageRoots? roots,
  void Function(String message)? onNotice,
}) async {
  return IndexedDbBackend(databaseName: name, onNotice: onNotice);
}
