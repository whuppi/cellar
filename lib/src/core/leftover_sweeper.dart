/// Removes what dead work left in a store, offered as
/// `BackendCapabilities.leftovers`.
///
/// The opening step of a backend sweeps its own leftovers when it opens. This
/// capability serves a long run: a delete that another handle blocked, or a
/// write whose process died meanwhile, is asked for again later. It removes
/// only what an owner proven gone left. On a store with no way to prove an
/// owner gone, it removes a leftover only when the deletion time proves it old
/// enough; with no time it removes nothing of other instances. It is safe at
/// any moment.
abstract interface class LeftoverSweeper {
  /// Removes what dead work left that this store can prove dead. Never throws
  /// for a leftover it cannot prove dead, and leaves what a live instance
  /// still needs.
  ///
  /// [deletionNow] is the time a deletion may believe, from the facade that
  /// owns deletion time; null means keep anything that would need a time.
  Future<void> sweep({DateTime? deletionNow});
}
