import 'dart:async';

import 'package:meta/meta.dart';

import 'report.dart';

/// What a check found when it ran without throwing.
enum CheckOutcome {
  /// The backend kept the promise.
  passed,

  /// The backend does not offer what the check is about.
  notApplicable,
}

/// One check of a suite: a promise of the contract, run over a fresh backend.
final class ContractCheck {
  /// Creates a check. Only the suites of this package make checks.
  @internal
  ContractCheck({
    required this.name,
    required Future<(CheckOutcome, String?)> Function() runner,
    this.timeout,
    this.tag,
  }) : _runner = runner;

  /// The name, with the names of its groups before it, separated by one space.
  final String name;

  /// How long a run over a healthy store may take, or null for no bound of
  /// its own.
  final Duration? timeout;

  /// What the suite's adapters read to tell one kind of check from another.
  @internal
  final String? tag;

  final Future<(CheckOutcome, String?)> Function() _runner;

  /// Runs the check. Completes with [CheckOutcome.passed], or with
  /// [CheckOutcome.notApplicable] when the backend does not offer what the
  /// check is about; throws when the backend breaks the promise: a
  /// [ConformanceFailure] for an expectation that was not met, or whatever
  /// the backend threw where nothing should be thrown.
  ///
  /// Each run has its own variables, cleanups and expectations, so two checks
  /// may run at the same time when `create` gives each its own backend. A
  /// check that a timeout gave up may still be using the backend `create` gave
  /// it.
  Future<CheckOutcome> run() async => (await _runner()).$1;

  /// Runs the check like [run], with the reason it does not apply.
  @internal
  Future<(CheckOutcome, String?)> runWithReason() => _runner();
}

/// Runs every check in order, each under its [ContractCheck.timeout], and
/// reports. One check's failure never stops the next.
@internal
Future<ConformanceReport> reportOf(
  String suite,
  List<ContractCheck> checks,
) async {
  final results = <ConformanceCheck>[];
  for (final check in checks) {
    try {
      var running = check.runWithReason();
      final bound = check.timeout;
      if (bound != null) {
        running = running.timeout(
          bound,
          onTimeout: () => throw ConformanceFailure(
            'did not finish within ${bound.inMilliseconds} ms',
          ),
        );
      }
      final (outcome, reason) = await running;
      results.add(
        ConformanceCheck(
          name: check.name,
          passed: true,
          applied: outcome == CheckOutcome.passed,
          detail: reason,
        ),
      );
    } on Object catch (error) {
      results.add(
        ConformanceCheck(
          name: check.name,
          passed: false,
          detail: error.toString(),
        ),
      );
    }
  }
  return ConformanceReport(suite: suite, checks: List.unmodifiable(results));
}
