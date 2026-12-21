/// Holds a stored record and a store's names to a format spec: pure Dart, with
/// no backend, so the batteries and the red samples share one judge.
library;

import 'package:cellar/src/format/record_check.dart';
import 'package:cellar/src/format/spec_types.dart';

/// The problems of [value] against [spec]: the library's own check, so the
/// encoders and the stores on disk are judged by one rule.
List<String> validateRecord(RecordSpec spec, Object? value) =>
    recordProblems(spec, value);

/// The result of holding a store's names to a spec.
typedef NameVerdict = ({
  /// What is wrong: a name that matches two rules, or a name under a reserved
  /// prefix that matches none.
  List<String> problems,

  /// Each name that matches exactly one rule, with that rule.
  Map<String, NameRule> matched,

  /// Names outside every rule and every reserved prefix: allowed, and listed.
  List<String> foreign,
});

/// Holds [names] of a store to [spec]: each name matches exactly one rule of
/// the spec, a name matching two is a problem, and a name matching none is
/// foreign, unless it lies under one of [reservedPrefixes], where it is a
/// problem.
NameVerdict validateNames(
  StoreSpec spec,
  List<String> names, {
  required List<String> reservedPrefixes,
}) {
  final problems = <String>[];
  final matched = <String, NameRule>{};
  final foreign = <String>[];
  for (final name in names) {
    final hits = [
      for (final rule in spec.names)
        if (_fullMatch(rule.pattern, name)) rule,
    ];
    if (hits.length == 1) {
      matched[name] = hits.single;
    } else if (hits.length > 1) {
      problems.add(
        '$name matches ${hits.length} rules: '
        '${hits.map((rule) => rule.id).join(', ')}',
      );
    } else if (reservedPrefixes.any(name.startsWith)) {
      problems.add('$name lies under a reserved folder and matches no rule');
    } else {
      foreign.add(name);
    }
  }
  return (problems: problems, matched: matched, foreign: foreign);
}

bool _fullMatch(String pattern, String text) {
  final match = RegExp(pattern).firstMatch(text);
  return match != null && match.start == 0 && match.end == text.length;
}
