/// The questions to `canEvict` in a row that got no answer in time, in one pass.
/// Each costs the pass its whole bound, so a callback that hangs would hold the
/// pass, and every pass after it, for as long as the bucket has objects. After
/// [stopsAt] of them the pass asks no more and keeps what it would have asked
/// about. The bucket remembers their [keys] (`BucketLedger.keepStuck`), and the
/// next pass goes on after them, so a callback that hangs for a few old objects
/// alone never shields the newer ones for good.
final class UnansweredRun {
  /// How many questions in a row may go without an answer before a pass asks no
  /// more.
  static const int stopsAt = 8;

  /// The keys of the questions in the run.
  final List<String> keys = [];

  /// Whether the pass asks no more.
  bool get stopped => keys.length >= stopsAt;

  /// The question about [key] got no answer in time.
  void unanswered(String key) => keys.add(key);

  /// A question was answered, by a yes or a no.
  void answered() => keys.clear();
}
