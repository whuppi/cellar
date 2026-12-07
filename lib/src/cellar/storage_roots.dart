/// The two native directories a default-constructed `Cellar` places
/// buckets under, resolved once per cellar.
///
/// `support` holds persistent buckets; `cache` holds buckets whose
/// `Lifecycle.inCacheRoot` is true (iOS/Android may evict there). On web
/// the default constructor uses IndexedDB and never consults roots.
///
/// The core never guesses these — no HOME/XDG/APPDATA conventions, no
/// plugin asks. Native cellars require them explicitly: Flutter apps
/// get them resolved by `package:cellar_flutter`'s `openCellar`;
/// servers and CLIs pass their configured data directories (or use
/// `Cellar.atPath` for a single explicit root).
///
/// This type is the whole of "where": the app says it, and this package
/// only decides how to store under it. Code that finds a folder does not
/// belong in this package; `docs/ARCHITECTURE.md`, "How and where", has
/// the rule.
class StorageRoots {
  /// Both directories, absolute native paths without trailing slashes.
  const StorageRoots({required this.support, required this.cache});

  /// Root for persistent buckets.
  final String support;

  /// Root for buckets whose `Lifecycle.inCacheRoot` is true.
  final String cache;
}
