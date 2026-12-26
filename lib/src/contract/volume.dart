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
/// A volume is not an object. No operation on one object, listing, count,
/// lifecycle pass or stored-bytes total reaches one, and a volume and an object
/// may have the same key: they are two spaces. The calls of a `Cellar` that
/// copy or move a prefix or a bucket take its volumes with them, and a clear
/// of the bucket deletes them.
///
/// Each time a volume comes into being it gets a new incarnation: a new path or
/// a new database name. A delete ends the incarnation, and a later `create`
/// makes a new one, so an engine that was still open on the old one can never
/// touch the new one.
///
/// The concrete form is the substrate's:
///
/// - [VolumeDirectory] — a folder. The engine names its own files in it.
/// - [VolumeIndexedDb] — an IndexedDB database name. An engine with an
///   IndexedDB-backed virtual filesystem lives inside it.
/// - [VolumeOpfsDirectory] — a folder of the origin private file system,
///   by path. An engine running in a worker opens files in it.
///
/// A consumer switches on the type exactly once, at the place that
/// opens the engine. Application code above that point holds a [Volume] and
/// names no platform.
///
/// A minor version may add a subtype for a new kind of store, so a `switch` has
/// a last branch: name the forms your engine can open, and refuse any other one.
abstract final class Volume {
  const Volume({required this.key});

  /// The key this volume lives under, scope-relative: the string the caller
  /// passed to `Volumes.create`.
  final String key;
}

/// A volume that is a folder on the filesystem.
final class VolumeDirectory extends Volume {
  /// Creates the folder form.
  const VolumeDirectory({required super.key, required this.path});

  /// The absolute path of the folder an engine opens its files in, in the
  /// filesystem's own form. It is valid until the volume is deleted or moved;
  /// never persist it, since the bucket's root can move between installs and
  /// the key cannot. Ask `create` again for the path of the volume now.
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
  /// Creates the database form.
  const VolumeIndexedDb({required super.key, required this.databaseName});

  /// The IndexedDB database an engine's virtual filesystem opens by this name.
  /// Valid until the volume is deleted or moved; ask `create` again for the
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

/// A volume that is a folder of the origin private file system.
final class VolumeOpfsDirectory extends Volume {
  /// Creates the folder form.
  const VolumeOpfsDirectory({required super.key, required this.path});

  /// The folder's path from the root that `navigator.storage.getDirectory()`
  /// answers, its segments joined by `/`, with no leading slash. It is valid
  /// until the volume is deleted or moved; ask `create` again for the path of
  /// the volume now.
  final String path;

  /// The segments of [path], one per folder, from the root.
  List<String> get segments => path.split('/');

  @override
  bool operator ==(Object other) =>
      other is VolumeOpfsDirectory && other.key == key && other.path == path;

  @override
  int get hashCode => Object.hash(key, path);

  @override
  String toString() => 'VolumeOpfsDirectory($key → $path)';
}

/// The forms a volume can take, what an engine is handed to open it. A key
/// that has no volume gets the form asked for; a key that has one keeps its
/// form.
///
/// A minor version may add a value; switch with a default.
enum VolumeForm {
  /// A folder of the engine's files: a directory where the store keeps files,
  /// or a folder of the origin private file system where the store is a
  /// database.
  directory,

  /// An IndexedDB database, which every page and worker can open.
  indexedDb,
}
