import 'dart:async';

import 'package:cellar/testing.dart';
import 'package:test/test.dart';

import 'kit_time.dart';
import 'timeouts.dart';

/// Runs the key-locks suite (`KeyLocksConformance`, in `lib/src/testing/`) as
/// one test per check, over the stacks [create] makes. A check the stack does
/// not offer is skipped, as the kit reports it.
///
/// [create] must return a backend over an empty store and an opener of a second
/// instance of that same store.
void runKeyLocksBattery(
  String label,
  FutureOr<KeyLocksStack> Function() create,
) {
  group('key locks — $label', () {
    final suite = KeyLocksConformance(
      create: (_) => create(),
      timeFactor: kitTimeFactor,
    );
    for (final check in suite.checks) {
      final bound = check.timeout;
      test(check.name, () async {
        final (outcome, reason) = await check.runWithReason();
        if (outcome != CheckOutcome.notApplicable) return;
        markTestSkipped(reason ?? 'not applicable');
      }, timeout: t((bound.inSeconds / kitTimeFactor).ceil()));
    }
  });
}
