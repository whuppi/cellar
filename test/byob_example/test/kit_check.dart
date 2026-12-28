import 'package:byob_example/map_backend.dart';
import 'package:cellar/testing.dart';
import 'package:test/test.dart';

/// Runs every check of cellar's kit on [MapBackend], one test per check. A
/// check that does not apply to the backend is skipped, as a check of the
/// kit's own runners is.
void main() {
  group('StorageBackend contract', () {
    _run(StorageBackendConformance(create: (_) => MapBackend()).checks);
  });

  group('identity', () {
    _run(IdentityConformance(create: (_) => MapBackend()).checks);
  });

  group('conditions', () {
    _run(
      ConditionsConformance(
        create: (_) =>
            ConditionsStack(backend: MapBackend(), files: null, dispose: null),
      ).checks,
    );
  });

  group('same key at once', () {
    _run(
      SameKeyConformance(
        create: (_) => SameKeyStack(
          backend: MapBackend(),
          checkResidue: null,
          dispose: null,
        ),
        serializesStreams: false,
        reportsProgress: false,
      ).checks,
    );
  });
}

void _run(List<ContractCheck> checks) {
  for (final check in checks) {
    test(check.name, () async {
      final outcome = await check.run();
      if (outcome == CheckOutcome.notApplicable) {
        markTestSkipped('not applicable to MapBackend');
      }
    });
  }
}
