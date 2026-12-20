/// Spans during which the browser page was hidden, as a diagnosis beside a
/// failure: a hidden page slows or stops its timers.
final class HiddenSpan {
  HiddenSpan(this.start);

  /// When the page became hidden.
  final DateTime start;

  /// When it became visible again, or null while it is still hidden.
  DateTime? end;
}

/// The hidden spans seen by one page, and the report of those that overlap a
/// test's window.
final class HiddenSpans {
  final List<HiddenSpan> _spans = [];
  HiddenSpan? _open;

  /// Notes that the page is [hidden] or visible at [at]. A second note of the
  /// same state changes nothing.
  void note({required bool hidden, required DateTime at}) {
    if (hidden) {
      if (_open != null) return;
      final span = HiddenSpan(at);
      _open = span;
      _spans.add(span);
      return;
    }
    final open = _open;
    if (open == null) return;
    open.end = at;
    _open = null;
  }

  /// The spans that overlap the window from [from] to [to].
  List<HiddenSpan> overlapping(DateTime from, DateTime to) => [
    for (final span in _spans)
      if (span.start.isBefore(to) &&
          (span.end == null || span.end!.isAfter(from)))
        span,
  ];

  /// Calls [printLine] once for each hidden span that overlaps the window
  /// from [from] to [to], and not at all when none does.
  void report(
    DateTime from,
    DateTime to, {
    required void Function(String) printLine,
  }) {
    for (final span in overlapping(from, to)) {
      final end = span.end ?? to;
      printLine(
        'the page was hidden from ${span.start.toIso8601String()} '
        'to ${end.toIso8601String()}',
      );
    }
  }
}
