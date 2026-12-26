/// Removing a whole bucket's store, offered as `BackendCapabilities.clearer`.
///
/// A prefix delete, an empty prefix included, touches objects only: it leaves
/// volumes and the reserved space alone. This capability is how
/// `Cellar.clearBucket`, and `Lifecycle.clearOnOpen` of a cellar with no
/// `keyPrefix`, remove every object, every volume and what else the reserved
/// space holds.
///
/// No 2.x release adds a member or a parameter here. A new ability is a new
/// capability, or a second interface that extends this one.
abstract interface class StoreClearer {
  /// Removes every object, every volume and what else the reserved space of
  /// this store holds, strangers in it included.
  ///
  /// What the store itself needs stays: its format mark, and where it has them
  /// the count of its commits, the lock files and the notes of volumes whose
  /// databases are still to be deleted. A file of another program that lies
  /// beside the objects on the filesystem stays when its name cannot be a
  /// key's.
  ///
  /// A streamed write that is still filling commits after the clear, or fails
  /// with `WriteError` and stores nothing. The filesystem can fail it, and so can
  /// a part store without holds when another instance clears it.
  ///
  /// A volume an engine holds open on a store that cannot remove it throws
  /// `VolumeInUseError` naming it, having removed everything else and left
  /// that volume as it was.
  Future<void> clear();
}
