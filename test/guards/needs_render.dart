// Reads tool/needs.yaml and renders its README table. Shared by the needs
// guard test and tool/needs.dart. It runs no test itself.
library;

import 'dart:io';

import 'package:yaml/yaml.dart';

/// The needs map, as plain maps and lists.
class NeedsMap {
  NeedsMap(this.shapes, this.rows, this.noApi);

  final Map<String, String> shapes;
  final List<Map<String, dynamic>> rows;
  final List<Map<String, dynamic>> noApi;

  Map<String, Map<String, dynamic>> get byRow => {
    for (final row in rows) row['row'] as String: row,
  };
}

const String needsBegin = '<!-- needs:begin -->';
const String needsEnd = '<!-- needs:end -->';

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

String _costText(Object? entry) => switch (entry) {
  String() => entry,
  Map() => entry['claim'] as String,
  _ => '$entry',
};

String _escapeCell(String value) => value.replaceAll('|', r'\|');

/// The generated "Which call do I use" table: every row of the map that is
/// built (not ruled), in map order.
String renderCallTable(NeedsMap data) {
  final lines = <String>[
    '| If you need to… | Call | Cost | Row |',
    '|:---|:---|:---|:---|',
  ];
  for (final row in data.rows) {
    if (row['ruled'] == true) continue;
    final need = _escapeCell(row['need'] as String);
    final call = '`${_escapeCell(row['call'] as String)}`';
    final cost = row['cost'] as Map?;
    final String costText;
    if (cost == null) {
      costText = '';
    } else {
      final plain = _escapeCell(_costText(cost['plain']));
      final encrypted = _escapeCell(_costText(cost['encrypted']));
      costText = plain == encrypted
          ? plain
          : 'plain: $plain; encrypted: $encrypted';
    }
    lines.add('| $need | $call | $costText | ${row['row']} |');
  }
  return lines.join('\n');
}
