/// Whether the system may delete a bucket's bytes on its own.
enum StoragePersistence {
  /// The system deletes the bytes only when the user or the application does.
  persistent,

  /// The system may delete the bytes without asking, to free space.
  bestEffort,

  /// Cellar cannot tell: a backend it did not place, or a browser without the
  /// Storage API.
  unknown,
}

/// The persistence of the storage a backend writes to: read it, or ask the
/// system to grant it.
///
/// This is `BackendCapabilities.persistence`.
abstract interface class PersistencePermission {
  /// What holds now. Asks the system every time; a grant can be revoked.
  Future<StoragePersistence> state();

  /// Asks the system to make the storage persistent, and answers what holds
  /// afterwards. Never throws for a refusal: a refusal is
  /// [StoragePersistence.bestEffort].
  Future<StoragePersistence> request();
}
