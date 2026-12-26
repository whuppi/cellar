/// The folders a cellar that keeps files places buckets under, resolved once
/// per cellar, each named by what the system does with the files in it.
///
/// `persistent` holds persistent buckets. `purgeable` holds buckets whose
/// `Lifecycle.purgeable` is true: the system may delete them to free space.
/// `noBackup` is optional. It holds buckets whose `BucketConfig.excludeFromBackup`
/// is true and which are not purgeable, where the system's backup skips the
/// folder and no flag is needed; on a system with no such folder, leave it
/// null. A store that keeps no files never consults roots.
///
/// The cellar moves no folder between roots. A bucket whose folder is under
/// `persistent` when `noBackup` is added opens where it is, and a new one is
/// made under `noBackup`. A changed `Lifecycle.purgeable` opens the root it
/// names, and the objects under the other root are not in the bucket. At each
/// open `Cellar(onNotice:)` hears of a folder that is not where the settings
/// say.
///
/// The core never guesses these — no HOME/XDG/APPDATA conventions, no
/// plugin asks. A cellar that keeps files requires them explicitly: Flutter
/// apps get them resolved by `package:cellar_flutter`'s `openCellar`;
/// servers and CLIs pass their configured data directories.
///
/// This type is the whole of "where": the app says it, and this package
/// only decides how to store under it. Code that finds a folder does not
/// belong in this package; `docs/ARCHITECTURE.md`, "How and where", has
/// the rule.
final class StorageRoots {
  /// The folders, as absolute paths without trailing slashes.
  const StorageRoots({
    required this.persistent,
    required this.purgeable,
    this.noBackup,
  });

  /// Folder for persistent buckets.
  final String persistent;

  /// Folder for buckets whose `Lifecycle.purgeable` is true.
  final String purgeable;

  /// Folder for buckets the system's backup must skip, where no flag does it.
  final String? noBackup;
}
