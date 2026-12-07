/// Thrown by a check whose expectation was not met.
final class ConformanceFailure implements Exception {
  /// Creates a failure.
  const ConformanceFailure(this.message);

  /// What was expected, and what happened.
  final String message;

  @override
  String toString() => message;
}

/// What one check found.
final class ConformanceCheck {
  /// Creates a result.
  const ConformanceCheck({
    required this.name,
    required this.passed,
    this.applied = true,
    this.detail,
  });

  /// What was checked.
  final String name;

  /// Whether the backend behaved as the contract says. A check that does not
  /// apply to the backend counts as passed.
  final bool passed;

  /// False when the backend does not offer what the check is about.
  final bool applied;

  /// What went wrong, or why the check does not apply.
  final String? detail;

  @override
  String toString() {
    if (!passed) return 'FAIL  $name\n        ${detail ?? ''}';
    if (!applied) return 'N/A   $name\n        ${detail ?? ''}'.trimRight();
    return 'PASS  $name';
  }
}

/// What a suite found.
///
/// The suite asserts nothing itself. It reports, and the caller decides what
/// to require, which keeps a test framework out of this package's
/// dependencies while leaving the checks public for a backend of the
/// application's own.
final class ConformanceReport {
  /// Creates a report.
  const ConformanceReport({required this.suite, required this.checks});

  /// Which suite ran.
  final String suite;

  /// Every check, in the order it ran.
  final List<ConformanceCheck> checks;

  /// Whether every check passed or did not apply.
  bool get passed => checks.every((check) => check.passed);

  /// The checks that did not pass.
  List<ConformanceCheck> get failures =>
      checks.where((check) => !check.passed).toList();

  /// How many checks ran.
  int get total => checks.length;

  @override
  String toString() {
    final buffer = StringBuffer()
      ..writeln(
        '$suite: ${checks.length - failures.length}/${checks.length} passed',
      );
    for (final check in checks) {
      buffer.writeln('  $check');
    }
    return buffer.toString().trimRight();
  }
}
