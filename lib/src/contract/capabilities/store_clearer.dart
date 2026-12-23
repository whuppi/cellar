/// Removing a whole bucket's store, offered as `BackendCapabilities.clearer`.
///
/// A prefix delete, an empty prefix included, touches objects only: it leaves
/// volumes and the reserved space alone. This capability is how
/// `Cellar.clearBucket` and `Lifecycle.clearOnOpen` remove every object and
/// the whole reserved space, strangers included.
abstract interface class StoreClearer {
  /// Removes every object and the whole reserved space of this store —
  /// strangers included — leaving an empty store a fresh open treats as new.
  ///
  /// A volume an engine holds open on a store that cannot remove it throws
  /// `VolumeInUseError` naming it, having removed everything else and left
  /// that volume as it was.
  Future<void> clear();
}
