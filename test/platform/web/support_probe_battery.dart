/// Asks the browser of this run for every browser call the web seam makes,
/// from the list `tool/support.yaml` yields (`support_probe.dart`, written by
/// `make support-write`). The compat data says from which version a browser
/// has a call; this is the browser's own answer. Invoked ONLY by the web
/// runner.
library;

import 'package:test/test.dart';

import 'support_probe.dart';

void runSupportProbeBattery() {
  group('support probe', () {
    test('this browser has every call the web seam needs', () {
      // A call the model excepts (the code detects it and takes another
      // path) is never in the list of missing calls; the report names it.
      printOnFailure(probeReport().join('\n'));
      expect(missingCalls(), isEmpty);
    });
  });
}
