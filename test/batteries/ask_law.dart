import 'package:test/test.dart';

/// What one value of an ask made the cellar do, as the test observed it: the
/// observation of the need (through the public API or a seam), and the notices
/// the cellar sent while it handled the value.
final class AskSeen {
  const AskSeen(this.seen, {this.notices = const []});

  /// What the need looks like under this value, equal for equal needs.
  final Object? seen;

  /// What the cellar said about the value, through `onNotice` or an answering
  /// API. Empty when it said nothing.
  final List<String> notices;
}

/// The outcome of one ask on one runner.
enum AskOutcome {
  /// The observation differs between the values: the ask is kept here.
  kept,

  /// The observation is equal and the cellar said so: a declared answer.
  declared,

  /// The observation is equal, nothing was said, and the test argues that the
  /// need is met here with no act.
  argued,

  /// The observation is equal, nothing was said, and nothing argues it. This is
  /// the illegal shape. A test lists it as expected only where the ask is
  /// known to be silent and not yet fixed.
  silent,
}

/// Observes an ask on a runner and returns its outcome.
///
/// Each of [values] is set on a cellar and observed. [metWithoutAction] is the
/// reason the need is met here with no act; a reason is required whenever the
/// outcome can be argued, so it must not be empty.
Future<AskOutcome> askLaw(
  String ask, {
  required List<Object?> values,
  required Future<AskSeen> Function(Object? value) observe,
  String? metWithoutAction,
}) async {
  if (metWithoutAction != null) {
    expect(
      metWithoutAction.trim(),
      isNotEmpty,
      reason: '$ask: metWithoutAction needs a reason',
    );
  }
  final seen = [for (final value in values) await observe(value)];
  final observations = {for (final s in seen) s.seen};
  if (observations.length > 1) return AskOutcome.kept;
  if (seen.any((s) => s.notices.isNotEmpty)) return AskOutcome.declared;
  if (metWithoutAction != null) return AskOutcome.argued;
  return AskOutcome.silent;
}
