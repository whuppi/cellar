/// Removes what dead work left in a store, offered as
/// `BackendCapabilities.leftovers`.
///
/// The opening step of a backend sweeps its own leftovers when it opens. This
/// capability serves a long run: a delete that another handle blocked, or a
/// write whose process died meanwhile, is asked for again later. It removes
/// what a finished delete left, and what a lock proves that nobody uses. A
/// leftover that no lock can judge goes only when the deletion time says that
/// it is more than 24 hours old; with no time it stays. On a filesystem with no
/// file locks, the leftovers of other instances wait for the next opening,
/// whatever their age, except a folder that an engine made again at the old
/// path of a volume: it goes here, by the 24 hours. It is safe at any moment.
///
/// No 2.x release adds a member or a parameter here. A new ability is a new
/// capability, or a second interface that extends this one.
abstract interface class LeftoverSweeper {
  /// Removes what dead work left that this store can prove dead. Never throws
  /// for a leftover it cannot prove dead, and leaves what a live instance
  /// still needs.
  ///
  /// [deletionNow] is the time a deletion may believe, from the facade that
  /// owns deletion time; null means keep anything that would need a time.
  Future<void> sweep({DateTime? deletionNow});
}
