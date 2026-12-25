/// The questions to `canEvict` in a row that got no answer in time, in one pass.
/// Each costs the pass its whole bound, so a callback that hangs would hold the
/// pass, and every pass after it, for as long as the bucket has objects. After
/// [stopsAt] of them the pass asks no more and keeps what it would have asked
/// about.
final class UnansweredRun {
  /// How many questions in a row may go without an answer before a pass asks no
  /// more.
  static const int stopsAt = 8;

  var _count = 0;

  /// Whether the pass asks no more.
  bool get stopped => _count >= stopsAt;

  /// A question got no answer in time.
  void unanswered() => _count++;

  /// A question was answered, by a yes or a no.
  void answered() => _count = 0;
}
