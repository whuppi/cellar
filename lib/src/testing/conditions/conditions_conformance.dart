import 'dart:async';

import 'package:cellar/backend.dart';
import 'package:cellar/src/testing/conditions/cellar_conditions_law.dart';
import 'package:cellar/src/testing/conditions/etag_law.dart';
import 'package:cellar/src/testing/conditions/failed_condition_law.dart';
import 'package:cellar/src/testing/conditions/if_absent_law.dart';
import 'package:cellar/src/testing/conditions/if_match_law.dart';
import 'package:cellar/src/testing/conditions/refused_conditions_law.dart';
import 'package:cellar/src/testing/kit/conformance_bucket.dart';
import 'package:cellar/src/testing/kit/contract_check.dart';
import 'package:cellar/src/testing/kit/report.dart';
import 'package:cellar/src/testing/kit/suite.dart';

/// A stack built for [ConditionsConformance], with what the suite cannot
/// reach through the contract.
final class ConditionsStack {
  /// A stack for [ConditionsConformance]: [backend] is the backend under test.
  const ConditionsStack({required this.backend, this.files, this.dispose});

  /// The backend under test.
  final StorageBackend backend;

  /// Every file the stack keeps in its store, or null when it has no files to
  /// look at. A failed condition must leave the same files as before it.
  final Future<List<String>> Function()? files;

  /// Disposes what the stack constructed, or null when disposing the stack is
  /// enough.
  final Future<void> Function()? dispose;
}

/// Conditional changes (`ifAbsent`, `ifMatch`) and the etags they rest on,
/// over a stack built by [create].
///
/// The checks of a stack that checks conditions and the checks of a stack
/// that refuses every conditional call before it changes anything are both in
/// [checks]; each answers [CheckOutcome.notApplicable] on the other kind of
/// stack. Which kind a stack is, `capabilities.conditions`, is the caller's
/// to assert.
final class ConditionsConformance {
  /// A suite over the stacks [create] makes.
  const ConditionsConformance({
    required this.create,
    this.checkTimeout = const Duration(seconds: 30),
    this.timeFactor = 1,
  });

  /// How long one check may run before it fails, on the reference
  /// machine: the one cellar's own tests are timed on.
  final Duration checkTimeout;

  /// Multiplies [checkTimeout], for a machine slower than the reference machine.
  final double timeFactor;

  /// A fresh, empty stack for each check.
  ///
  /// Its argument is the name of the bucket the stack is built for: give it to
  /// an encryption layer, which binds every object to it. A stack with no
  /// encryption may ignore it.
  final FutureOr<ConditionsStack> Function(String bucket) create;

  /// Every check, in order.
  ///
  /// Each run of a check has its own variables, cleanups and expectations, so
  /// two checks may run at the same time when `create` gives each its own
  /// stack. A check that a timeout gave up may still be using the stack
  /// `create` gave it.
  List<ContractCheck> get checks => collectChecks(
    (suite) => conditionsChecks(suite, create),
    bound: checkTimeout * timeFactor,
  );

  /// Runs every check and reports; asserts nothing.
  Future<ConformanceReport> run() => reportOf('conditions', checks);
}

/// The tag of the checks of a stack that checks conditions.
const String supportedTag = 'supported';

/// The tag of the checks of a stack that refuses conditions.
const String refusedTag = 'refused';

/// Declares every check of the conditions on [s].
void conditionsChecks(
  Suite s,
  FutureOr<ConditionsStack> Function(String bucket) create,
) {
  late ConditionsStack built;
  late StorageBackend stack;

  s.setUp(() async {
    built = await create(conformanceBucket);
    stack = built.backend;
  });

  s.tearDown(() => (built.dispose ?? stack.dispose)());

  s.tagged(supportedTag, () {
    s.setUp(() {
      if (!stack.capabilities.conditions) {
        s.notApplicable('this stack checks no conditions');
      }
    });
    ifAbsentLaw(s, () => built);
    ifMatchLaw(s, () => built);
    etagLaw(s, () => built);
    failedConditionLaw(s, () => built);
    cellarConditionsLaw(s, () => built);
  });
  s.tagged(refusedTag, () {
    s.setUp(() {
      if (stack.capabilities.conditions) {
        s.notApplicable('this stack checks conditions');
      }
    });
    refusedConditionsLaw(s, () => built);
  });
}
