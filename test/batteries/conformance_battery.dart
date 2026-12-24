import 'package:cellar/backend.dart';
import 'package:cellar/src/testing/identity/identity_conformance.dart';
import 'package:cellar/src/testing/kit/contract_check.dart';
import 'package:cellar/src/testing/kit/suite.dart';
import 'package:cellar/src/testing/storage_backend/storage_backend_conformance.dart';
import 'package:test/test.dart';

import '../harness/kit_time.dart';
import '../harness/timeouts.dart';

/// Runs the [StorageBackend] contract (`StorageBackendConformance`, in
/// `lib/src/testing/`) as one test per check.
///
/// Every backend cellar ships — Local, IndexedDb, Chunked, Encrypted, plus
/// any custom [StorageBackend] — must pass it identically, on the VM and in
/// Chrome. Invoke once per backend from a runner.
///
/// [create] must return a fresh, empty backend for each test.
/// [supportsMaterialize] gates the platform-handle check: an in-memory store
/// and a bare part-store engine have no filesystem path or Blob URL to hand
/// out, so they pass `false`; where it is `true`, a backend that hands out no
/// handle fails.
void runStorageBackendConformance(
  String label, {
  required StorageBackend Function() create,
  bool supportsMaterialize = false,
}) {
  group('StorageBackend conformance — $label', () {
    final suite = StorageBackendConformance(
      create: create,
      timeFactor: kitTimeFactor,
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
