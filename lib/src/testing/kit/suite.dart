import 'dart:async';

import 'package:cellar/src/testing/kit/contract_check.dart';
import 'package:cellar/src/testing/kit/expect.dart' as kit;
import 'package:cellar/src/testing/kit/report.dart';

/// Thrown inside a running check to end it as not applicable.
final class _NotApplicable implements Exception {
  const _NotApplicable(this.reason);

  final String reason;
}

class _Group {
  _Group(this.parent, this.name);

  final _Group? parent;
  final String name;
  final List<FutureOr<void> Function()> setUps = [];
  final List<FutureOr<void> Function()> tearDowns = [];
}

/// What one run of a check has collected so far.
class _Running {
  /// Each failure a pending expectation found, or null for a held one.
  final List<Future<({Object error, StackTrace? trace})?>> pending = [];
  final List<FutureOr<void> Function()> cleanups = [];
}

/// Collects the checks of a suite, in the vocabulary a test file uses:
/// groups, set-ups, tear-downs and checks.
///
/// A suite function takes a [Suite], declares its checks on it and uses its
/// [expect], [addCleanup] and [notApplicable] inside them. A [Suite] runs one
/// check at a time; the checks of [collectChecks] each run on a suite of
/// their own.
final class Suite {
  /// Creates an empty suite whose checks each run under [bound].
  Suite({this.bound = defaultCheckTimeout});

  /// How long each check may run; see [ContractCheck.timeout].
  final Duration bound;

  final _Group _root = _Group(null, '');
  late _Group _current = _root;
  String? _tag;
  final List<ContractCheck> _checks = [];

  /// The run in progress.
  _Running? _running;

  /// The checks declared so far, in the order of their declaration.
  List<ContractCheck> get checks => List.unmodifiable(_checks);

  /// Declares the checks of [body] under the name [name]. Names join with one
  /// space.
  void group(String name, void Function() body) {
    final outer = _current;
    _current = _Group(outer, name);
    try {
      body();
    } finally {
      _current = outer;
    }
  }

  /// Marks every check declared in [body] with [tag], which an adapter reads
  /// through [tagOf]. It is a group that adds nothing to a name: the set-ups
  /// and tear-downs declared in [body] belong to its checks alone.
  void tagged(String tag, void Function() body) {
    final outerTag = _tag;
    final outer = _current;
    _tag = tag;
    _current = _Group(outer, '');
    try {
      body();
    } finally {
      _tag = outerTag;
      _current = outer;
    }
  }

  /// Runs [fn] before each check of the group, after the set-ups of the groups
  /// around it.
  void setUp(FutureOr<void> Function() fn) => _current.setUps.add(fn);

  /// Runs [fn] after each check of the group, before the tear-downs of the
  /// groups around it, however the check ended.
  void tearDown(FutureOr<void> Function() fn) => _current.tearDowns.add(fn);

  /// Declares one check.
  void check(String name, FutureOr<void> Function() body) {
    final groups = <_Group>[];
    for (_Group? at = _current; at != null; at = at.parent) {
      groups.insert(0, at);
    }
    final fullName = [
      for (final group in groups)
        if (group.name.isNotEmpty) group.name,
      name,
    ].join(' ');
    _checks.add(
      ContractCheck(
        name: fullName,
        timeout: bound,
        tag: _tag,
        runner: () => _execute(groups, body),
      ),
    );
  }

  /// The run in progress, or a [StateError] outside a check.
  _Running _runOf(String what) =>
      _running ?? (throw StateError('$what needs a running check.'));

  /// Runs [fn] when the running check ends, after its body and before its
  /// tear-downs, the last added first.
  void addCleanup(FutureOr<void> Function() fn) =>
      _runOf('addCleanup').cleanups.add(fn);

  /// Ends the running check, from its body or a set-up, as not applicable.
  Never notApplicable(String reason) => throw _NotApplicable(reason);

  /// Throws a [ConformanceFailure] unless [actual] matches [matcher], like the
  /// top-level [kit.expect], and also takes an asynchronous matcher: the
  /// running check waits for it after its body returns, and fails when it
  /// fails.
  void expect(Object? actual, Object? matcher, {String? reason}) {
    final wrapped = kit.wrap(matcher);
    if (wrapped is! kit.AsyncMatcher) {
      kit.expect(actual, wrapped, reason: reason);
      return;
    }
    final mismatch = wrapped.checkAsync(actual);
    if (mismatch is! Future<String?>) {
      if (mismatch != null) {
        kit.fail(kit.failureMessage(actual, wrapped, mismatch, reason));
      }
      return;
    }
    _runOf('expect with an asynchronous matcher').pending.add(
      mismatch.then<({Object error, StackTrace? trace})?>(
        (found) => found == null
            ? null
            : (
                error: ConformanceFailure(
                  kit.failureMessage(actual, wrapped, found, reason),
                ),
                trace: null,
              ),
        onError: (Object error, StackTrace trace) =>
            (error: error, trace: trace),
      ),
    );
  }

  Future<(CheckOutcome, String?)> _execute(
    List<_Group> groups,
    FutureOr<void> Function() body,
  ) async {
    final running = _Running();
    _running = running;
    var outcome = CheckOutcome.passed;
    String? reason;
    ({Object error, StackTrace? trace})? failure;
    var reached = 0;
    try {
      for (final group in groups) {
        reached++;
        for (final setUp in group.setUps) {
          await setUp();
        }
      }
      await body();
      for (var at = 0; at < running.pending.length; at++) {
        final found = await running.pending[at];
        if (found != null) {
          failure = found;
          break;
        }
      }
    } on _NotApplicable catch (error) {
      outcome = CheckOutcome.notApplicable;
      reason = error.reason;
    } on Object catch (error, trace) {
      failure = (error: error, trace: trace);
    }
    for (final cleanup in running.cleanups.reversed) {
      failure = await _guarded(cleanup, failure);
    }
    for (var at = reached - 1; at >= 0; at--) {
      for (final tearDown in groups[at].tearDowns.reversed) {
        failure = await _guarded(tearDown, failure);
      }
    }
    if (identical(_running, running)) _running = null;
    if (failure != null) {
      Error.throwWithStackTrace(
        failure.error,
        failure.trace ?? StackTrace.current,
      );
    }
    return (outcome, reason);
  }

  /// Runs [step], and returns the first failure of the run: [earlier], or
  /// what [step] threw when there was none.
  Future<({Object error, StackTrace? trace})?> _guarded(
    FutureOr<void> Function() step,
    ({Object error, StackTrace? trace})? earlier,
  ) async {
    try {
      await step();
    } on Object catch (error, trace) {
      return earlier ?? (error: error, trace: trace);
    }
    return earlier;
  }
}

/// The checks [declare] makes, in order. Each run of one calls [declare] again
/// on a [Suite] of its own and runs the check at its index there, so a run has
/// its own variables, cleanups and pending expectations, and two runs, of one
/// check or of two, may overlap.
///
/// Throws a [StateError], when a check runs, if [declare] now makes no check
/// of the same name at its index.
List<ContractCheck> collectChecks(
  void Function(Suite suite) declare, {
  Duration bound = defaultCheckTimeout,
}) {
  final first = Suite(bound: bound);
  declare(first);
  return [
    for (final (index, check) in first._checks.indexed)
      ContractCheck(
        name: check.name,
        timeout: bound,
        tag: check.tag,
        runner: () => _runOnFreshSuite(declare, index, check.name, bound),
      ),
  ];
}

Future<(CheckOutcome, String?)> _runOnFreshSuite(
  void Function(Suite suite) declare,
  int index,
  String name,
  Duration bound,
) async {
  final suite = Suite(bound: bound);
  declare(suite);
  final checks = suite._checks;
  if (index >= checks.length || checks[index].name != name) {
    throw StateError(
      'The checks of the suite changed between two collections: "$name" is '
      'not the check at index $index.',
    );
  }
  return checks[index].runUnbounded();
}

/// The tag a check was declared under with [Suite.tagged], or null.
String? tagOf(ContractCheck check) => check.tag;
