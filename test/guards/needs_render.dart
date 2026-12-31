// Reads tool/needs.yaml and renders its generated blocks: the four choosers of
// README.md and the list of promised rows in docs/CAPABILITY_ROADMAP.md. Shared by the needs guard test and
// tool/needs.dart. It runs no test itself.
library;

import 'dart:io';

import 'package:yaml/yaml.dart';

/// The needs map, as plain maps and lists.
class NeedsMap {
  NeedsMap(this.shapes, this.rows, this.noApi, this.choices);

  final Map<String, String> shapes;
  final List<Map<String, dynamic>> rows;
  final List<Map<String, dynamic>> noApi;

  /// The rows each chooser of the README lists, in the README's order.
  final Map<String, List<String>> choices;

  Map<String, Map<String, dynamic>> get byRow => {
    for (final row in rows) row['row'] as String: row,
  };
}

/// The README blocks that are choosers: one table each, in README order.
const List<String> choiceBlocks = ['write', 'read', 'list', 'delete'];

/// The block that lists the rows the design promises, as bullets.
const String laterBlock = 'later';

/// Every block tool/needs.dart writes, in README order, the later list last.
const List<String> generatedBlocks = [...choiceBlocks, laterBlock];

/// The file that holds [block].
String fileOfBlock(String block) =>
    block == laterBlock ? 'docs/CAPABILITY_ROADMAP.md' : 'README.md';

String needsBegin(String block) => '<!-- needs:begin $block -->';

String needsEnd(String block) => '<!-- needs:end $block -->';

Object? _plain(Object? value) => switch (value) {
  YamlMap() => {
    for (final entry in value.entries)
      entry.key.toString(): _plain(entry.value),
  },
  YamlList() => [for (final item in value) _plain(item)],
  _ => value,
};

/// Reads [path], tool/needs.yaml by default.
NeedsMap loadNeeds([String path = 'tool/needs.yaml']) {
  final raw = _plain(loadYaml(File(path).readAsStringSync())) as Map;
  final choices = (raw['readme_choices'] as Map?) ?? const <String, Object?>{};
  return NeedsMap(
    {
      for (final entry in (raw['shapes'] as Map).entries)
        entry.key as String: entry.value as String,
    },
    [
      for (final row in raw['rows'] as List)
        (row as Map).cast<String, dynamic>(),
    ],
    [
      for (final gap in (raw['no_api'] as List? ?? const []))
        (gap as Map).cast<String, dynamic>(),
    ],
    {
      for (final entry in choices.entries)
        entry.key as String: [
          for (final id in entry.value as List) id as String,
        ],
    },
  );
}

/// The name a caller writes a row's primary call by: the first member's
/// short name, without its owner or parameters.
String callNameOf(Map<String, dynamic> row) {
  final first = (row['members'] as List).first as String;
  final noParams = first.split('(').first;
  return noParams.contains('.') ? noParams.split('.').last : noParams;
}

/// The generated "Not for" line of [notFor] in a row whose target rows live
/// in [data]: `Not for: <need>; use <call>.` or `Not for: <need>.`
String notForLine(Map<String, dynamic> notFor, NeedsMap data) {
  final need = notFor['need'] as String;
  final use = notFor['use'] as String?;
  if (use == null) return 'Not for: $need.';
  final target = data.byRow[use];
  if (target == null) return 'Not for: $need; use $use.';
  // A row the design promises and no code holds yet: no call to name.
  if (target['ruled'] == true) return 'Not for: $need.';
  return 'Not for: $need; use ${callNameOf(target)}.';
}

/// The names a row's Use cell gives: the `Cellar` methods among its members,
/// bare, in member order.
List<String> useNamesOf(Map<String, dynamic> row) {
  final names = <String>[];
  for (final member in row['members'] as List) {
    final bare = (member as String).split('(').first;
    if (!bare.startsWith('Cellar.')) continue;
    final name = bare.substring('Cellar.'.length);
    if (name.contains('.') || names.contains(name)) continue;
    names.add(name);
  }
  return names;
}

/// Every way the README blocks cannot be printed from [data]: a chooser that
/// names no row, a row with no Cellar method or no `say`, a promised row in a
/// chooser, a `say` no chooser names. Empty when the blocks can be printed.
List<String> needsProblems(NeedsMap data) {
  final hits = <String>[];
  final chosen = <String, String>{};
  for (final block in data.choices.keys) {
    if (!choiceBlocks.contains(block)) {
      hits.add(
        'readme_choices names $block, which the README has no block for',
      );
    }
  }
  for (final block in choiceBlocks) {
    final ids = data.choices[block];
    if (ids == null) {
      hits.add('readme_choices has no $block');
      continue;
    }
    for (final id in ids) {
      final row = data.byRow[id];
      if (row == null) {
        hits.add('$block: $id is no row');
        continue;
      }
      if (chosen.containsKey(id)) {
        hits.add('$id is in ${chosen[id]} and in $block');
      }
      chosen[id] = block;
      if (row['ruled'] == true) {
        hits.add('$id is ruled, so no chooser lists it');
      }
      if (useNamesOf(row).isEmpty) {
        hits.add('$id: no Cellar method among its members, so no Use');
      }
      final say = row['say'];
      if (say is! String || say.trim().isEmpty) hits.add('$id: no say');
    }
  }
  for (final row in data.rows) {
    if (row['say'] != null && !chosen.containsKey(row['row'])) {
      hits.add('${row['row']}: a say, but no chooser lists it');
    }
  }
  return hits;
}

String _escapeCell(String value) => value.replaceAll('|', r'\|');

/// A chooser's table: the rows [block] lists, in its order, with the header
/// "I want to", "Use", "Good to know".
String renderChoice(NeedsMap data, String block) {
  final lines = <String>[
    '| I want to | Use | Good to know |',
    '|:---|:---|:---|',
  ];
  for (final id in data.choices[block] ?? const <String>[]) {
    final row = data.byRow[id]!;
    final use = [for (final name in useNamesOf(row)) '`$name`'].join(', ');
    lines.add(
      '| ${_escapeCell(row['need'] as String)} | ${_escapeCell(use)} '
      '| ${_escapeCell(row['say'] as String)} |',
    );
  }
  return lines.join('\n');
}

/// The "later" block: one bullet per row marked `ruled`, in map order, each
/// need written as a sentence.
String renderLater(NeedsMap data) => [
  for (final row in data.rows)
    if (row['ruled'] == true) '- ${_sentence(row['need'] as String)}',
].join('\n');

String _sentence(String need) =>
    '${need[0].toUpperCase()}${need.substring(1)}.';

/// The text of the block [block], without its markers.
String renderBlock(NeedsMap data, String block) =>
    block == laterBlock ? renderLater(data) : renderChoice(data, block);
