/// A space inside a bucket that an engine keeps open and rewrites in place.
///
/// Cellar's objects are bytes that land whole and are never edited where
/// they sit. Some things an app keeps are not that: a database, an index, a
/// model an inference runtime pages through. An engine (a database engine, a
/// runtime) opens them where they are and rewrites them as it goes. A
/// [Volume] is how cellar gives such an engine a place and a lifetime: cellar
/// makes it, lists it, sizes it, copies, moves and deletes it, and hands the
/// engine what the engine needs to open it. Cellar never reads or writes
/// what the engine keeps in it.
///
/// A volume is not an object. No object operation, listing, count, lifecycle
/// pass or stored-bytes total reaches one, and a volume and an object may
/// have the same key: they are two spaces.
///
/// Each time a volume comes into being it gets a new incarnation: a new path
/// or a new database name. A delete removes the incarnation, and a later
/// `create` makes a new one, so an engine that was still open on the old one can
/// never touch the new one.
///
/// The concrete form is the substrate's:
///
/// - [VolumeDirectory] — a native folder. The engine names its own files in
///   it.
/// - [VolumeIndexedDb] — an IndexedDB database name. An engine with an
///   IndexedDB-backed virtual filesystem lives inside it.
///
/// A consumer switches on the sealed type exactly once, at the place that
/// opens the engine. Application code above that point holds a [Volume] and
/// names no platform.
sealed class Volume {
  const Volume({required this.key});

  /// The key this volume lives under, scope-relative: the string the caller
  /// passed to `Volumes.create`.
  final String key;
}

/// A volume on a native filesystem: a folder.
final class VolumeDirectory extends Volume {
  /// Creates the native form.
  const VolumeDirectory({required super.key, required this.path});

  /// The absolute path of the folder an engine opens its files in, in the
  /// system's own form (backslashes on Windows). It is valid
  /// until the volume is deleted or moved; never persist it, since the
  /// bucket's root can move between installs and the key cannot. Ask `create`
  /// again for the path of the volume now.
  final String path;

  @override
  bool operator ==(Object other) =>
      other is VolumeDirectory && other.key == key && other.path == path;

  @override
  int get hashCode => Object.hash(key, path);

  @override
  String toString() => 'VolumeDirectory($key → $path)';
}

/// A volume on the IndexedDB substrate: a database cellar owns.
final class VolumeIndexedDb extends Volume {
  /// Creates the web form.
  const VolumeIndexedDb({required super.key, required this.databaseName});

  /// The IndexedDB database an engine's virtual filesystem opens by this
  /// name. Valid until the volume is deleted or moved; ask `create` again for the
  /// name of the volume now.
  final String databaseName;

  @override
  bool operator ==(Object other) =>
      other is VolumeIndexedDb &&
      other.key == key &&
      other.databaseName == databaseName;

  @override
  int get hashCode => Object.hash(key, databaseName);

  @override
  String toString() => 'VolumeIndexedDb($key → $databaseName)';
}
