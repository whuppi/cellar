import 'dart:async';

import 'package:cellar/src/cellar/storage_roots.dart';
import 'package:cellar/src/core/durability.dart';
import 'package:cellar/src/core/storage_backend.dart';
import 'package:cellar/src/backends/indexed_db/indexed_db_backend.dart';

/// Create a web (IndexedDB) [StorageBackend] for one bucket.
///
/// Each bucket gets its own IndexedDB database named `{name}__{bucket}`,
/// so the browser tracks buckets as separate storage units. (Note:
/// `Cellar.wipeBucket` currently clears records via `deletePrefix('')`
/// rather than `indexedDB.deleteDatabase` — same end state, done through
/// the backend interface.)
///
/// `inCacheRoot` is accepted for API uniformity with native but is a no-op
/// on web — IndexedDB quota is origin-wide, not per-DB.
/// `osBackup` is also a no-op on web — there's no iCloud/Time Machine
/// equivalent for IndexedDB.
/// `durability` is the durability hint of every write transaction.
/// `checksum` and `verifyReads` are as in `BucketConfig`.
/// `onNotice` hears, once, that the page has no Web Locks, so other tabs on
/// the bucket's database are not coordinated with this one.
Future<StorageBackend> initBackendForBucket({
  required String name,
  required String bucket,
  required bool inCacheRoot,
  bool osBackup = true,
  Durability durability = Durability.relaxed,
  bool checksum = false,
  bool verifyReads = false,
  StorageRoots? roots,
  void Function(String message)? onNotice,
}) async {
  return _sweeping(
    IndexedDbBackend(
      databaseName: '${name}__$bucket',
      durability: durability,
      checksum: checksum,
      verifyReads: verifyReads,
      onNotice: onNotice,
    ),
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
  return _sweeping(IndexedDbBackend(databaseName: name, onNotice: onNotice));
}

/// Starts [backend]'s sweep without waiting for it, and ignores its failure:
/// the next commit or delete of a key removes what a sweep would have. It
/// starts only when the backend's locks reach every tab, since a sweep that
/// does not see another tab's writers could remove what they are filling.
IndexedDbBackend _sweeping(IndexedDbBackend backend) {
  // The tombstones of deleted volumes need no coordination: a database that
  // is asked to go goes for every tab, and an open never waits for it.
  unawaited(
    backend.sweepTombstones().then<void>((_) {}, onError: (Object _) {}),
  );
  if (backend.coordination.acrossInstances) {
    unawaited(backend.sweep().then<void>((_) {}, onError: (Object _) {}));
  }
  return backend;
}
