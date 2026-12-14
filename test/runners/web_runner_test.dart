/// Runs the IDENTICAL batteries as native_runner_test.dart, in a real
/// Chrome — plus the suites only a browser can host: conformance over
/// real IndexedDB, Blob-URL materialization, and volumes. The list is in
/// web_batteries.dart, shared with web_no_writable_runner_test.dart.
///
/// Run with `dart test -p chrome test/runners/web_runner_test.dart`
/// (never `flutter test --platform chrome` — see dart_test.yaml).
@TestOn('browser')
library;

import 'package:test/test.dart';

import 'web_batteries.dart';

void main() {
  runWebBatteries();
}
