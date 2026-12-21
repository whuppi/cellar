/// Holds a stored record and a store's names to a format spec: pure Dart, with
/// no backend, so the batteries and the red samples share one judge.
library;

import 'package:cellar/src/format/spec_types.dart';

/// The problems of [value] against [spec], one per line. A value that is not
/// a map, a required field that is absent, a field the spec does not list, a
/// type the field does not allow, a string that does not match its pattern,
/// and the problems of a nested record, prefixed with the field's name.
List<String> validateRecord(RecordSpec spec, Object? value) {
  if (value is! Map) return ['${spec.name} is not a map'];
  final problems = <String>[];
  final known = {for (final field in spec.fields) field.name};
  for (final field in spec.fields) {
    if (field.presence == Presence.required && !value.containsKey(field.name)) {
      problems.add('${spec.name}: required field ${field.name} is absent');
    }
  }
  for (final key in value.keys) {
    if (!known.contains(key)) {
      problems.add('${spec.name}: field $key is not in the spec');
    }
  }
  for (final field in spec.fields) {
    if (!value.containsKey(field.name)) continue;
    problems.addAll(_fieldProblems(spec.name, field, value[field.name]));
  }
  return problems;
}

List<String> _fieldProblems(String where, FieldSpec field, Object? value) {
  final problems = <String>[];
  final type = _typeOf(value);
  if (type == null) {
    problems.add(
      '$where.${field.name} holds a value of no JSON type this spec knows',
    );
    return problems;
  }
  if (!field.types.contains(type)) {
    problems.add(
      '$where.${field.name} is ${type.name}, and the spec allows '
      '${field.types.map((t) => t.name).join(', ')}',
    );
  }
  final pattern = field.pattern;
  if (pattern != null && value is String && !_fullMatch(pattern, value)) {
    problems.add('$where.${field.name} does not match $pattern');
  }
  final nested = field.record;
  if (nested != null && value is Map) {
    for (final line in validateRecord(nested, value)) {
      problems.add('${field.name}.$line');
    }
  }
  return problems;
}

JsonType? _typeOf(Object? value) => switch (value) {
  null => JsonType.nullValue,
  int() => JsonType.integer,
  String() => JsonType.string,
  bool() => JsonType.boolean,
  Map() => JsonType.object,
  _ => null,
};

bool _fullMatch(String pattern, String text) {
  final match = RegExp(pattern).firstMatch(text);
  return match != null && match.start == 0 && match.end == text.length;
}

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
