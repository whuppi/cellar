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

  test(
    'a test ended as an error with none said is where the run was cut off',
    () {
      String start(int id, String name) =>
          '{"type":"testStart","test":{"id":$id,"name":"$name"}}';
      String done(int id, String result) =>
          '{"type":"testDone","testID":$id,"result":"$result"}';
      final report = [
        start(1, 'good'),
        done(1, 'success'),
        start(2, 'red'),
        '{"type":"error","testID":2,"error":"Bad state"}',
        done(2, 'error'),
        start(3, 'killer'),
        done(3, 'error'),
        start(4, 'after it'),
        done(4, 'error'),
      ];
      expect(cutOffTests(report.join('\n')), ['killer', 'after it']);
      expect(cutOffTests(report.take(5).join('\n')), isEmpty);
    },
  );
}
