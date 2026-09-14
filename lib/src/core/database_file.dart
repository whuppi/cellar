/// A key an engine holds open and rewrites in place.
///
/// Cellar's objects are bytes streamed whole. Some things an app keeps are
/// not that: a database, a model file. An engine (a database engine, an
/// inference runtime) opens them where they sit and pages through them;
/// nobody streams them. An [DatabaseFile] is how cellar addresses such a
/// thing by key — cellar names it, lists it, copies and deletes it, and
/// hands the engine what the engine needs to open it. Cellar never reads
/// or writes its bytes.
///
/// The concrete form is the substrate's:
///
/// - [DatabaseFilePath] — a native filesystem path inside the backend's
///   directory for the key. Anything that opens a file by path or
///   descriptor opens it directly.
/// - [DatabaseFileIndexedDb] — an IndexedDB database cellar owns for the
///   key. An engine with an IndexedDB-backed virtual filesystem lives
///   inside it; cellar knows nothing about what it holds.
///
/// A consumer switches on the sealed type exactly once, at the place that
/// opens the engine. Application code above that point holds an
/// [DatabaseFile] and names no platform.
sealed class DatabaseFile {
  const DatabaseFile({required this.key});

  /// The key this file lives under, scope-relative — the same string the
  /// caller passed to `Cellar.databaseFile`.
  final String key;
}

/// A database file on a native filesystem substrate.
final class DatabaseFilePath extends DatabaseFile {
  /// Creates the native form.
  const DatabaseFilePath({required super.key, required this.path});

  /// The absolute path an engine opens. Valid for as long as the key
  /// exists; never persist it — the backend's root can move between
  /// installs, the key cannot.
  final String path;

  @override
  bool operator ==(Object other) =>
      other is DatabaseFilePath && other.key == key && other.path == path;

  @override
  int get hashCode => Object.hash(key, path);

  @override
  String toString() => 'DatabaseFilePath($key → $path)';
}

/// A database file on the IndexedDB substrate.
final class DatabaseFileIndexedDb extends DatabaseFile {
  /// Creates the web form.
  const DatabaseFileIndexedDb({required super.key, required this.databaseName});

  /// The IndexedDB database cellar owns for this key. The engine's VFS
  /// opens it by this name; cellar copies and deletes it by this name.
  final String databaseName;

  @override
  bool operator ==(Object other) =>
      other is DatabaseFileIndexedDb &&
      other.key == key &&
      other.databaseName == databaseName;

  @override
  int get hashCode => Object.hash(key, databaseName);

  @override
  String toString() => 'DatabaseFileIndexedDb($key → $databaseName)';
}
