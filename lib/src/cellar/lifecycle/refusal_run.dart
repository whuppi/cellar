/// The deletes refused in a row in one pass. A store where every delete is
/// refused would otherwise be asked once per object, each a refusal of a
/// second; after [stopsAt] of them in a row the pass stops. The bucket keeps the
/// keys it failed on (`BucketLedger.keepStuck`), and the next pass passes over them,
/// so a few objects that cannot go never shield the newer ones for good.
///
/// Only the store's own failures count: a delete it refused, or an object it
/// cannot read. An object `canEvict` keeps, or one that changed meanwhile, is
/// passed over and counts for nothing.
final class RefusalRun {
  /// How many deletes in a row may fail before a pass stops.
  static const int stopsAt = 8;

  /// The most keys a bucket remembers from passes that stopped. Past it the
  /// list starts again empty, from the oldest object.
  static const int remembers = 1024;

  var _count = 0;

  /// Whether the run has reached [stopsAt].
  bool get stopped => _count == stopsAt;

  /// Counts one eviction. A call that removed or found no object ([cleared])
  /// clears the run, a failure adds one, and a kept object that did not fail
  /// leaves the run as it is.
  void record({required bool cleared, required bool failed}) {
    if (cleared) {
      _count = 0;
    } else if (failed) {
      _count++;
    }
  }
}
