/// The deletes refused in a row in one pass. A store where every delete is
/// refused would otherwise be asked once per object, each a refusal of a
/// second; after [stopsAt] of them in a row the pass stops, and the next pass
/// starts again from the oldest object.
final class RefusalRun {
  /// How many deletes in a row may fail before a pass stops.
  static const int stopsAt = 8;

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
