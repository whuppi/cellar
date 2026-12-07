import 'package:cellar/src/testing/conditions_conformance.dart';
import 'package:cellar/src/testing/contract_check.dart';
import 'package:cellar/src/testing/suite.dart';
import 'package:test/test.dart';

import '../harness/timeouts.dart';

export 'package:cellar/testing.dart' show ConditionsStack;

/// Runs the conditional changes (`ifAbsent`, `ifMatch`) and the versions they
/// rest on (`ConditionsConformance`, in `lib/src/testing/`) as one test per
/// check, over a stack built by [create].
///
/// [conditions] is what the stack must answer in `capabilities.conditions`:
/// the tests then are the cases of a stack that checks conditions, or the
/// refusal of every conditional call of a stack that cannot. Platform-blind,
/// so every runner calls it with the stacks it can build.
void runConditionsBattery(
  String label,
  ConditionsStack Function() create, {
  required bool conditions,
}) {
  group('conditions — $label', () {
    test('the stack answers the capability it is expected to', () async {
      final built = create();
      try {
        expect(built.stack.capabilities.conditions, conditions);
      } finally {
        await (built.close ?? built.stack.dispose)();
      }
    });

    final expected = conditions ? supportedTag : refusedTag;
    for (final check in ConditionsConformance(create: create).checks) {
      if (tagOf(check) != expected) continue;
      final bound = check.timeout;
      test(check.name, () async {
        final (outcome, reason) = await check.runWithReason();
        if (outcome == CheckOutcome.notApplicable) {
          fail(
            'the stack answers its capability, so the check applies: $reason',
          );
        }
      }, timeout: bound == null ? null : t(bound.inSeconds));
    }
  });
}
