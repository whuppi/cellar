import 'package:cellar/backend.dart';
import 'package:cellar/src/testing/identity/identity_conformance.dart';
import 'package:cellar/src/testing/kit/contract_check.dart';
import 'package:cellar/src/testing/kit/suite.dart';
import 'package:cellar/src/testing/storage_backend/storage_backend_conformance.dart';
import 'package:test/test.dart';

import '../harness/damageable_store.dart';
import '../harness/kit_time.dart';
import '../harness/timeouts.dart';

/// The least decorator there is: a [ForwardingBackend] and nothing of its own.
final class AddsNothing extends ForwardingBackend {
  /// Over [inner], whose objects the kit can damage through it.
  AddsNothing(super.inner) {
    damageable(this, (key) => damageObject(inner, key));
  }
}

/// Runs the [StorageBackend] contract (`StorageBackendConformance`, in
/// `lib/src/testing/`) as one test per check.
///
/// Every backend cellar ships — Local, IndexedDb, Chunked, Encrypted, plus
/// any custom [StorageBackend] — must pass it identically, on the VM and in
/// Chrome. Invoke once per backend from a runner.
///
/// [create] must return a fresh, empty backend for each test, built for the
/// bucket it is given.
/// [supportsMaterialize] gates the platform-handle check: an in-memory store
/// and a bare part-store engine have no filesystem path or Blob URL to hand
/// out, so they pass `false`; where it is `true`, a backend that hands out no
/// handle fails. A backend that [damageObject] of the harness cannot damage
/// fails the checks about a damaged object; [canDamage] is false only where the
/// platform gives a test no way to do it.
void runStorageBackendConformance(
  String label, {
  required StorageBackend Function(String bucket) create,
  bool supportsMaterialize = false,
  bool canDamage = true,
}) {
  group('StorageBackend conformance — $label', () {
    final suite = StorageBackendConformance(
      create: create,
      timeFactor: kitTimeFactor,
      damageObject: canDamage ? damageObject : null,
    );
    for (final check in suite.checks) {
      final isMaterialize = tagOf(check) == materializeTag;
      if (isMaterialize && !supportsMaterialize) continue;
      final bound = check.timeout;
      test(check.name, () async {
        final (outcome, reason) = await check.runWithReason();
        if (outcome != CheckOutcome.notApplicable) return;
        if (isMaterialize) {
          fail('a backend that hands out handles must: $reason');
        }
        markTestSkipped(reason ?? 'not applicable');
      }, timeout: t((bound.inSeconds / kitTimeFactor).ceil()));
    }
  });

  group('identity conformance — $label', () {
    final suite = IdentityConformance(
      create: create,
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
