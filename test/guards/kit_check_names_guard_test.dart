// vm-only: reads the golden list with dart:io.
@TestOn('vm')
library;

import 'dart:io';

import 'package:test/test.dart';

import 'kit_check_names.dart';

/// The check names of the four public suites as they were before the layout
/// changed. A user runs them in this order, so the list may not change.
const _golden = 'test/guards/kit_check_names.txt';

void main() {
  test('the four public suites name their checks in the golden order', () {
    expect(kitCheckNames(), equals(File(_golden).readAsLinesSync()));
  });
}
