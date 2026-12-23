// vm-only: reads lib and tool/layout_ratchet.tsv with dart:io.
@TestOn('vm')
library;

import 'dart:io';

import 'package:test/test.dart';

import 'layout_rules.dart';

/// The ratchet: the layout breaches that exist today, one row each.
const _ratchetPath = 'tool/layout_ratchet.tsv';

/// The rows of [listed] that belong to [rule].
Map<String, int> _forRule(Map<String, int> listed, String rule) => {
  for (final e in listed.entries)
    if (e.key.startsWith('$rule\t')) e.key: e.value,
};

void main() {
  final listed = parseRatchet(File(_ratchetPath).readAsStringSync());
  final runs = runLayoutRules();

  test('the ratchet lists only rules this guard runs', () {
    final ruleNames = runs.map((r) => r.rule).toSet();
    final unknown = {for (final key in listed.keys) key.split('\t').first}
        .difference(ruleNames);
    expect(unknown, isEmpty);
  });

  for (final run in runs) {
    final nothing = run.checked == 0 ? '; nothing to check yet' : '';
    test(
      '${run.rule}: ${run.description} (checked ${run.checked} files$nothing)',
      () {
        final problems = ratchetProblems(
          _forRule(listed, run.rule),
          countBreaches(run.breaches),
        );
        expect(problems, isEmpty, reason: problems.join('\n'));
      },
    );
  }

  test(
    'the ratchet: a new breach fails, and a row whose count is stale fails',
    () {
      expect(ratchetProblems({'L1\ta\tx': 1}, {'L1\ta\tx': 1}), isEmpty);
      expect(ratchetProblems({}, {'L1\ta\tx': 1}), hasLength(1));
      expect(ratchetProblems({'L1\ta\tx': 2}, {'L1\ta\tx': 1}), hasLength(1));
      expect(ratchetProblems({'L1\ta\tx': 1}, {}), hasLength(1));
    },
  );

  test('the ratchet file parses to the rows it holds', () {
    expect(
      parseRatchet('# note\nrule\tfile\twhat\tcount\nL1\ta.dart\tx\t2\n'),
      {'L1\ta.dart\tx': 2},
    );
  });
}
