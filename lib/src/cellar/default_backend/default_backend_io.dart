import 'package:cellar/src/backends/file_system/bucket_folder.dart';
import 'package:cellar/src/backends/file_system/file_system_backend.dart';
import 'package:cellar/src/cellar/storage_roots.dart';
import 'package:cellar/src/contract/durability.dart';
import 'package:cellar/src/contract/storage_backend.dart';
import 'package:cellar/src/contract/storage_notice.dart';

/// Create a native (dart:io) [StorageBackend] for one bucket.
///
/// The bucket's folder is named by its name through the file system's name
/// rule, so a bucket named like a Windows device (`con`) opens in its encoded
/// folder (`!!con`). The app's [name] is the developer's own folder, like the
/// roots, and stays as given.
///
/// [name] — the cellar's storage area name (e.g. `'my_app'`).
/// [bucket] — the bucket name within that area (e.g. `'main'`,
/// `'image_cache'`).
/// [purgeable] — when true, place the bucket under [StorageRoots.purgeable]
/// (the system may delete there). When false, use [StorageRoots.persistent],
/// or [StorageRoots.noBackup] when [excludeFromBackup] is set and that root is
/// given. A bucket whose folder is under `persistent` and not yet under
/// `noBackup` is opened where it is; no folder is ever moved between roots.
/// [excludeFromBackup] — when true on iOS/macOS, exclude the bucket's
/// directory from iCloud backup (iOS) and Time Machine (macOS) via the
/// attribute behind the `kCFURLIsExcludedFromBackupKey` resource property.
/// Elsewhere the bucket is placed as above, or [onNotice] says once that the
/// system may back it up.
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
/// processes on the bucket's folder are not coordinated with this one. It also
/// hears at each open that the bucket was opened outside `noBackup`, and of
/// each folder of the bucket that lies under another of the [roots].
Future<StorageBackend> initBackendForBucket({
  required String name,
  required String bucket,
  required bool purgeable,
  bool excludeFromBackup = false,
  Durability durability = Durability.relaxed,
  bool checksum = false,
  bool verifyReads = false,
  StorageRoots? roots,
  void Function(StorageNotice notice)? onNotice,
  Duration? heldStoreWait,
}) async {
  if (roots == null) {
    throw StateError(
      'cellar: Cellar(name:) on native platforms needs roots. Flutter '
      'apps: use package:cellar_flutter — openCellar() resolves them. '
      'Servers/CLIs: pass Cellar(roots: StorageRoots(persistent: ..., '
      "purgeable: ...)) with your configured data directories, or "
      'Cellar.withBackends over a FileSystemBackend.',
    );
  }
  String under(String root) => '$root/$name/';
  final folders = BucketFolders(bucket);
  final noBackup = roots.noBackup;
  var root = roots.persistent;
  // Whether the settings place the bucket under noBackup while its folder is
  // still under persistent: an earlier release had no such root. It is opened
  // where it is, or its objects would seem to be gone.
  var notYetMoved = false;
  if (purgeable) {
    root = roots.purgeable;
  } else if (excludeFromBackup && noBackup != null) {
    notYetMoved =
        await folders.heldIn(under(noBackup)) == null &&
        await folders.heldIn(under(roots.persistent)) != null;
    if (!notYetMoved) root = noBackup;
  }
  // The no-backup root keeps the bucket out of backup by its place, so the
  // flag is not asked there: it would only say the system cannot do it.
  final excludedByPlace =
      !purgeable && excludeFromBackup && noBackup != null && !notYetMoved;
  final folder = await folders.folderIn(under(root), adoptPlain: true);
  if (onNotice != null) {
    await folders.tellOfPlaces(
      onNotice,
      opened: folder,
      noBackup: notYetMoved ? under(noBackup!) : null,
      others: [
        for (final other in [roots.persistent, roots.purgeable, ?noBackup])
          if (other != root) under(other),
      ],
    );
  }
  return FileSystemBackend(
    folder,
    excludeFromBackup: excludeFromBackup && !excludedByPlace,
    durability: durability,
    checksum: checksum,
    verifyReads: verifyReads,
    purgeable: purgeable,
    onNotice: onNotice,
  );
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
  void Function(StorageNotice notice)? onNotice,
}) async {
  return FileSystemBackend(
    await BucketFolders(bucket)
        .folderIn('$root/.cellar-plaintext/', adoptPlain: false),
    excludeFromBackup: true,
    onNotice: onNotice,
  );
}

/// Return a platform-default [StorageBackend] suitable for consumers
/// that need a bare local backend with no buckets — e.g. as the
/// local-cache layer of a custom remote-backend composition.
///
/// Native: a [FileSystemBackend] under `roots.persistent/$name` — [roots]
/// is required here for the same no-guessing rule as
/// [initBackendForBucket].
/// Web (via the conditional import): an `IndexedDbBackend` named
/// [name]; roots are not consulted. [onNotice] is as in
/// [initBackendForBucket].
Future<StorageBackend> initDefaultBackend({
  required String name,
  StorageRoots? roots,
  void Function(StorageNotice notice)? onNotice,
}) async {
  if (roots == null) {
    throw StateError(
      'cellar: initDefaultBackend on native platforms needs roots — '
      'pass StorageRoots(persistent: ..., purgeable: ...).',
    );
  }
  return FileSystemBackend('${roots.persistent}/$name', onNotice: onNotice);
}
