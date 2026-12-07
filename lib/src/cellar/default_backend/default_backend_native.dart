import 'package:cellar/src/backends/file_system/file_system_backend.dart';
import 'package:cellar/src/cellar/storage_roots.dart';
import 'package:cellar/src/core/durability.dart';
import 'package:cellar/src/core/storage_backend.dart';

/// Create a native (dart:io) [StorageBackend] for one bucket.
///
/// [name] — the cellar's storage area name (e.g. `'my_app'`).
/// [bucket] — the bucket name within that area (e.g. `'main'`,
/// `'image_cache'`).
/// [inCacheRoot] — when true, place the bucket under [StorageRoots.cache]
/// (iOS/Android may evict there). When false, use [StorageRoots.support].
/// [osBackup] — when false on iOS/macOS, exclude the bucket's
/// directory from iCloud backup (iOS) and Time Machine (macOS) via the
/// `kCFURLIsExcludedFromBackupKey` resource property. No-op elsewhere.
/// [durability] — what a power cut may take back from the bucket's writes;
/// see [Durability].
/// [checksum] and [verifyReads] — as in `BucketConfig`.
/// [roots] — the caller-supplied directories. REQUIRED on native: the
/// core never guesses storage locations (no HOME/XDG/APPDATA
/// conventions, no plugin asks). Flutter apps get them resolved by
/// `package:cellar_flutter`'s `openCellar`; servers and CLIs pass their
/// configured paths. A lookup added here would break the rule of
/// `docs/ARCHITECTURE.md`, "How and where".
/// [onNotice] hears, once, that the filesystem has no file locks, so other
/// processes on the bucket's folder are not coordinated with this one.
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
  if (roots == null) {
    throw StateError(
      'cellar: Cellar(name:) on native platforms needs roots. Flutter '
      'apps: use package:cellar_flutter — openCellar() resolves them. '
      'Servers/CLIs: pass Cellar(roots: StorageRoots(support: ..., '
      "cache: ...)) with your configured data directories, or use "
      'Cellar.atPath.',
    );
  }
  final root = inCacheRoot ? roots.cache : roots.support;
  final backend = FileSystemBackend(
    '$root/$name/$bucket',
    osBackup: osBackup,
    durability: durability,
    checksum: checksum,
    verifyReads: verifyReads,
    onNotice: onNotice,
  );
  // Best-effort sweep of any tombstones left by a prior session
  // (Windows delete-while-open workaround). No-op on POSIX.
  await backend.sweepTombstones();
  return backend;
}

/// The store an encrypted bucket decrypts into for `materialize`, or null
/// where this step builds none (the web).
///
/// Native: a [FileSystemBackend] under `[root]/.cellar-plaintext/[bucket]`,
/// outside the bucket's own folder and excluded from the system's backup
/// where the system can. A bucket name starts with a letter, so no bucket
/// can be named `.cellar-plaintext`. Leftovers of dead instances are swept.
/// [onNotice] is as in [initBackendForBucket].
Future<StorageBackend?> initPlaintextBackend({
  required String root,
  required String bucket,
  void Function(String message)? onNotice,
}) async {
  final backend = FileSystemBackend(
    '$root/.cellar-plaintext/$bucket',
    osBackup: false,
    onNotice: onNotice,
  );
  await backend.sweepTombstones();
  return backend;
}

/// Return a platform-default [StorageBackend] suitable for consumers
/// that need a bare local backend with no buckets — e.g. as the
/// local-cache layer of a custom remote-backend composition.
///
/// Native: a [FileSystemBackend] under `roots.support/$name` — [roots]
/// is required here for the same no-guessing rule as
/// [initBackendForBucket].
/// Web (via the conditional import): an `IndexedDbBackend` named
/// [name]; roots are not consulted. [onNotice] is as in
/// [initBackendForBucket].
Future<StorageBackend> initDefaultBackend({
  required String name,
  StorageRoots? roots,
  void Function(String message)? onNotice,
}) async {
  if (roots == null) {
    throw StateError(
      'cellar: initDefaultBackend on native platforms needs roots — '
      'pass StorageRoots(support: ..., cache: ...).',
    );
  }
  final backend = FileSystemBackend(
    '${roots.support}/$name',
    onNotice: onNotice,
  );
  await backend.sweepTombstones();
  return backend;
}
