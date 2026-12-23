// vm-only: reads lib with dart:io.
@TestOn('vm')
library;

import 'package:test/test.dart';

import 'layout_rules.dart';

void main() {
  for (final run in runLayoutRules()) {
    test('${run.rule}: ${run.description} (checked ${run.checked} files)', () {
      expect(run.checked, isPositive, reason: 'the rule looks at no file');
      expect([
        for (final b in run.breaches)
          '${b.file}: ${b.what}${b.count > 1 ? ' (${b.count})' : ''}',
      ], isEmpty);
    });
  }
}
