import 'package:cellar/src/core/database_file.dart';

/// A backend that can hold database files.
///
/// Deliberately NOT part of [StorageBackend]: that contract is what every
/// backend can honor, and a remote object store cannot host a file an
/// engine holds open. Backends that can — the filesystem, IndexedDB —
/// implement this beside the contract. Decorators implement it by
/// forwarding to the backend they wrap, and throw
/// `DatabaseFileUnsupportedError` when that backend is not a host.
///
/// Database files are outside encryption: the engine owns the bytes, and an
/// encrypting decorator forwards these calls untouched.
///
/// [StorageBackend]: package:cellar/src/core/storage_backend.dart
abstract interface class DatabaseFileHost {
  /// Resolves [key] as a database file, doing whatever the substrate needs
  /// so an engine can open it — a parent directory on native, a registry
  /// record on web. Never touches bytes; calling it twice answers the
  /// same file.
  Future<DatabaseFile> databaseFile(String key);

  /// Whether this backend tracks [key] as a database file.
  ///
  /// A filesystem cannot tell a file's kind apart — every key IS a file —
  /// so it answers false, and its ordinary object operations already
  /// cover database files. A substrate that keeps database files apart from
  /// objects answers from its registry.
  Future<bool> isDatabaseFile(String key);

  /// Copies the database file at [sourceKey] to [destKey] on [dest].
  ///
  /// [dest] is another host of the same substrate — typically another
  /// bucket of the same cellar. On native this is a file copy; on web
  /// it is a whole-database copy. The engine at [sourceKey] should be
  /// closed, or at least quiescent, for the copy to be consistent.
  Future<void> copyDatabaseFile(
    String sourceKey,
    DatabaseFileHost dest,
    String destKey,
  );
}
