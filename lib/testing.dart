/// The checks a backend of the application's own must pass, as code to run.
///
/// Two suites ship here, with no test framework behind them:
///
/// - `StorageBackendConformance`: the `StorageBackend` contract. Round trips,
///   missing keys, metadata, listing, copy and move, ranges, key conflicts and
///   disposal mean the same thing on every backend.
/// - `ConditionsConformance`: conditional changes (`ifAbsent`, `ifMatch`) and
///   the versions they rest on, over a stack that checks them or one that
///   refuses them.
///
/// A suite asserts nothing. It builds a fresh backend for each check, runs the
/// check, and leaves the verdict to the caller, in one of two ways. A report,
/// for one test or one script:
///
/// ```dart
/// final report = await StorageBackendConformance(
///   create: MyBackend.new,
/// ).run();
/// expect(report.passed, isTrue, reason: report.toString());
/// ```
///
/// Or one test per check, so a failure names the check:
///
/// ```dart
/// final suite = StorageBackendConformance(create: MyBackend.new);
/// for (final check in suite.checks) {
///   test(check.name, check.run);
/// }
/// ```
///
/// Each run of a check has its own variables, cleanups and expectations, so
/// two checks may run at the same time when `create` gives each its own
/// backend. A check that a timeout gave up may still be using the backend
/// `create` gave it.
///
/// A check that is about something the backend does not offer, a mover or a
/// file handle, completes with `CheckOutcome.notApplicable` and counts as
/// passed in a report.
library;

export 'src/testing/conditions_conformance.dart'
    show ConditionsConformance, ConditionsStack;
export 'src/testing/contract_check.dart' show CheckOutcome, ContractCheck;
export 'src/testing/report.dart'
    show ConformanceCheck, ConformanceFailure, ConformanceReport;
export 'src/testing/storage_backend_conformance.dart'
    show StorageBackendConformance;
