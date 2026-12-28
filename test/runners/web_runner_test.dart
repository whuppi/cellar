/// Runs the IDENTICAL batteries as native_runner_test.dart, in a real
/// Chrome — plus the suites only a browser can host: conformance over
/// real IndexedDB, Blob-URL materialization, and volumes. The list is in
/// web_batteries.dart, shared with web_no_writable_runner_test.dart.
///
/// Run with `dart test -p chrome test/runners/web_runner_test.dart`
/// (never `flutter test --platform chrome` — see dart_test.yaml).
@TestOn('browser')
library;

import 'dart:async';

import 'package:test/test.dart';
import 'package:web/web.dart' as web;

import '../harness/hidden_spans.dart';
import '../platform/web/compat_driver_web.dart';
import '../platform/web/test_databases.dart';
import 'web_batteries.dart';

void main() {
  endDatabasesWithTheirTest();
  final hidden = HiddenSpans();
  StreamSubscription<web.Event>? visibilitySub;
  setUpAll(() {
    hidden.note(
      hidden: web.document.visibilityState == 'hidden',
      at: DateTime.now(),
    );
    visibilitySub = web.CustomEventProviders.visibilityChangeEvent
        .forTarget(web.document)
        .listen((_) {
          hidden.note(
            hidden: web.document.visibilityState == 'hidden',
            at: DateTime.now(),
          );
        });
  });
  tearDownAll(() async {
    await visibilitySub?.cancel();
  });

  setUp(() {
    final start = DateTime.now();
    addTearDown(() {
      hidden.report(start, DateTime.now(), printLine: printOnFailure);
    });
  });

  test('a hidden span overlapping a test window is printed; one outside is '
      'not', () {
    final fake = HiddenSpans();
    fake.note(hidden: true, at: DateTime.utc(2026, 1, 1, 0, 0, 0));
    fake.note(hidden: false, at: DateTime.utc(2026, 1, 1, 0, 0, 10));

    final overlapping = <String>[];
    fake.report(
      DateTime.utc(2026, 1, 1, 0, 0, 5),
      DateTime.utc(2026, 1, 1, 0, 0, 20),
      printLine: overlapping.add,
    );
    expect(overlapping, hasLength(1));
    expect(overlapping.single, contains('the page was hidden from'));

    final outside = <String>[];
    fake.report(
      DateTime.utc(2026, 1, 1, 0, 0, 11),
      DateTime.utc(2026, 1, 1, 0, 0, 20),
      printLine: outside.add,
    );
    expect(outside, isEmpty);
  });

  runWebBatteries();
  registerCompatIndexedDbTests();
}
