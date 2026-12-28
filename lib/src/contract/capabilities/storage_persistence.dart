/// Whether the system may delete a bucket's bytes on its own.
///
/// A minor version may add a value; switch with a default.
enum StoragePersistence {
  /// The system deletes the bytes only when the user or the application does.
  persistent,

  /// The system may delete the bytes without asking, to free space.
  bestEffort,

  /// Cellar cannot tell: a backend it did not place, or a store without the
  /// Storage API.
  unknown,
}

/// The persistence of the storage a backend writes to: read it, or ask the
/// system to grant it.
///
/// This is `BackendCapabilities.persistence`.
///
/// No 2.x release adds a member or a parameter here. A new ability is a new
/// capability, or a second interface that extends this one.
abstract interface class PersistencePermission {
  /// What holds now. Asks the system every time; a grant can be revoked.
  Future<StoragePersistence> state();

  /// Asks the system to make the storage persistent, and answers what holds
  /// afterwards. Never throws for a refusal: a refusal is
  /// [StoragePersistence.bestEffort].
  Future<StoragePersistence> request();
}
