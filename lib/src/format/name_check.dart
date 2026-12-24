/// Holds a name a store is asked to change to its owner's spec: every changing
/// call passes [checkChangingName] before it reaches the disk, the browser or
/// the part store, so cellar cannot create a name its spec does not list.
library;

import 'package:cellar/src/format/record_check.dart' show FormatSpecViolation;
import 'package:cellar/src/format/spec_types.dart';

final class _CompiledRule {
  const _CompiledRule(this.rule, this.pattern);

  final NameRule rule;
  final RegExp pattern;
}

/// The compiled patterns of each spec, built once per spec instance.
final Expando<List<_CompiledRule>> _compiled = Expando<List<_CompiledRule>>();

List<_CompiledRule> _rulesOf(StoreSpec spec) => _compiled[spec] ??= [
  for (final rule in [...spec.names, ...spec.carries])
    _CompiledRule(rule, RegExp(rule.pattern)),
];

/// The one rule of [spec] that [relative] matches in full, or null when it
/// matches none. [relative] is the name from the store's root: a path under the
/// base folder, an IndexedDB store and key, a part store record key.
///
/// Throws [FormatSpecViolation] when two rules match, since that is a bug in
/// the spec, not in the caller's name.
NameRule? ruleFor(StoreSpec spec, String relative) {
  final hits = [
    for (final compiled in _rulesOf(spec))
      if (_fullMatch(compiled.pattern, relative)) compiled.rule,
  ];
  if (hits.length > 1) {
    throw FormatSpecViolation('${spec.owner} names', [
      '$relative matches ${hits.length} rules: ${hits.map((rule) => rule.id).join(', ')}',
    ]);
  }
  return hits.isEmpty ? null : hits.single;
}

/// Refuses a change to [relative] that [spec] does not allow: a name no rule
/// lists, inside the reserved space or outside it, is a violation for a call
/// that creates, changes or removes something. [call] names the call for the
/// message.
void checkChangingName(
  StoreSpec spec,
  String relative, {
  required String call,
}) {
  if (ruleFor(spec, relative) != null) return;
  throw FormatSpecViolation('${spec.owner} names', [
    '$call changes $relative, which no rule of the ${spec.owner} spec lists',
  ]);
}

bool _fullMatch(RegExp pattern, String text) {
  final match = pattern.firstMatch(text);
  return match != null && match.start == 0 && match.end == text.length;
}
