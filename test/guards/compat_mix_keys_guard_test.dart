/// No key and no folder segment of a committed mix's pool may equal another in all
/// but letter case. A case-insensitive volume keeps one file for both, so a fixture
/// would depend on the machine that wrote it. Checked over the whole pool, so every
/// run of the mix is covered.
library;

import 'package:test/test.dart';

import '../../tool/compat/core/fixture_plan.dart';
import '../../tool/compat/core/ops.dart';

/// The groups of [names] that are equal in all but letter case, each with its
/// distinct spellings. Empty when none.
List<Set<String>> _caseTwins(Iterable<String> names) {
  final byLower = <String, Set<String>>{};
  for (final name in names.toSet()) {
    byLower.putIfAbsent(name.toLowerCase(), () => {}).add(name);
  }
  return [
    for (final spellings in byLower.values)
      if (spellings.length > 1) spellings,
  ];
}

void main() {
  test('no key or folder segment of a mix is a case-only twin of another', () {
    expect(compatMixes.keys.toSet(), {
      'fixture',
      'edge',
      'edgeSealed',
      'chunk64',
      'chunkEnc',
      'oneChunk',
    });
    for (final entry in compatMixes.entries) {
      final keys = entry.value.keys ?? keyPool;
      final segments = [for (final key in keys) ...key.split('/')];
      expect(
        _caseTwins(keys),
        isEmpty,
        reason: '${entry.key}: keys equal in all but case',
      );
      expect(
        _caseTwins(segments),
        isEmpty,
        reason: '${entry.key}: folder segments equal in all but case',
      );
    }
  });
}
