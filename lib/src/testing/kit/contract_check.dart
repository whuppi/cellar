import 'dart:async';

import 'package:cellar/src/testing/kit/report.dart';
import 'package:meta/meta.dart';

/// What a check found when it ran without throwing.
///
/// A minor version may add a value; switch with a default.
enum CheckOutcome {
  /// The backend kept the promise.
  passed,

  /// The backend does not offer what the check is about.
  notApplicable,
}

/// The bound of one check, when the entry point is not given one: long enough
/// for a run over a healthy store on the reference machine, and no longer.
const Duration defaultCheckTimeout = Duration(seconds: 30);

/// One check of a suite: a promise of the contract, run over a fresh backend.
final class ContractCheck {
  /// Creates a check. Only the suites of this package make checks.
  @internal
  ContractCheck({
    required this.name,
    required this._runner,
    required this.timeout,
    this.tag,
  });

  /// The name, with the names of its groups before it, separated by one space.
  final String name;

  /// How long a run may take. A run past it fails with a [ConformanceFailure]
  /// that gives this bound, and the backend it used is never reused: the next
  /// check gets a fresh one.
  final Duration timeout;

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
  Future<CheckOutcome> run() async => (await runWithReason()).$1;

  /// Runs the check like [run], with the reason it does not apply, under its
  /// [timeout].
  @internal
  Future<(CheckOutcome, String?)> runWithReason() => runUnbounded().timeout(
    timeout,
    onTimeout: () => throw ConformanceFailure(
      'did not finish within ${timeout.inMilliseconds} ms',
    ),
  );

  /// Runs the check like [runWithReason], with no bound of its own: the
  /// suite that collected it has bounded it already.
  @internal
  Future<(CheckOutcome, String?)> runUnbounded() => _runner();
}

/// Runs every check in order, each under its [ContractCheck.timeout], and
/// reports. One check's failure never stops the next.
@internal
Future<ConformanceReport> reportOf(
  String suite,
  List<ContractCheck> checks,
) async {
  final results = <CheckResult>[];
  for (final check in checks) {
    try {
      final (outcome, reason) = await check.runWithReason();
      results.add(
        CheckResult(
          name: check.name,
          passed: true,
          applied: outcome == CheckOutcome.passed,
          detail: reason,
        ),
      );
    } on Object catch (error) {
      results.add(
        CheckResult(name: check.name, passed: false, detail: error.toString()),
      );
    }
  }
  return ConformanceReport(suite: suite, checks: List.unmodifiable(results));
}
