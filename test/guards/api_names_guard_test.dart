// vm-only: reads the sources of lib with dart:io, and parses them.
@TestOn('vm')
library;

import 'dart:io';

import 'package:test/test.dart';

import 'api_surface.dart';

/// The words of tool/api_words.tsv, each mapped to its kind.
Map<String, String> _words() {
  final out = <String, String>{};
  for (final line in File('tool/api_words.tsv').readAsLinesSync()) {
    if (line.isEmpty || line.startsWith('#')) continue;
    final cells = line.split('\t');
    out[cells[0]] = cells[1];
  }
  return out;
}

/// The allowed full names of tool/api_words_allowed.tsv, with the line each is on.
Map<String, String> _allowed() {
  final out = <String, String>{};
  for (final line in File('tool/api_words_allowed.tsv').readAsLinesSync()) {
    if (line.isEmpty || line.startsWith('#')) continue;
    final cells = line.split('\t');
    out[cells[0]] = cells[1];
  }
  return out;
}

/// The public names of lib/cellar.dart that carry a listed word and are not
/// allowed, as `full name: word (kind)`. A stale allowed name is returned as
/// `stale allowed name: full`.
List<String> nameHits() {
  final words = _words();
  final allowed = _allowed();
  final names = exportedNames('lib/cellar.dart');
  final seen = <String>{};
  final hits = <String>[];
  final matched = <String>{};
  for (final name in names) {
    if (!seen.add(name.full)) continue;
    if (allowed.containsKey(name.full)) {
      matched.add(name.full);
      continue;
    }
    for (final word in splitWords(name.identifier)) {
      final kind = words[word];
      if (kind != null) hits.add('${name.full}: $word ($kind)');
    }
  }
  for (final full in allowed.keys) {
    if (!matched.contains(full)) hits.add('stale allowed name: $full');
  }
  return hits;
}

void main() {
  test('no public name of the facade carries a platform or a means', () {
    final found = nameHits();
    expect(
      found,
      _expected,
      reason:
          'the name hits must be exactly the expected list, which stage 2 '
          'empties:\n${found.join('\n')}',
    );
  });
}

/// The name hits the tree has today. Every allowed name carries a reason; the
/// stage's fixes empty this list, and a line is never added here.
const _expected = <String>[];
