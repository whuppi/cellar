// vm-only: reads a json reporter file of a test run with dart:io.
@TestOn('vm')
library;

import 'dart:io';

import 'package:test/test.dart';

import '../../tool/hung_tests.dart';

void main() {
  test('a test that started and never finished is named, the rest is not', () {
    final text = File('test/guards/fixtures/one_finished_one_hung.json')
        .readAsStringSync();
    final result = unfinishedTests(text);
    expect(result.unfinished, ['blocked isolate: a busy loop']);
    expect(result.unreadable, 1, reason: 'the last line is cut off by a kill');
  });
}
