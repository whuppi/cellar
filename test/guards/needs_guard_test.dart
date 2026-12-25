// vm-only: reads lib/ and tool/needs.yaml with dart:io, and parses them.
@TestOn('vm')
library;

import 'dart:io';

import 'package:analyzer/dart/ast/ast.dart';
import 'package:test/test.dart';

import 'api_surface.dart';
import 'needs_render.dart';

const List<String> _libraries = ['lib/cellar.dart', 'lib/serve.dart'];

/// The public full names of every facade library the tree has.
Set<String> _publicNames() {
  final names = <String>{};
  for (final entry in _libraries) {
    if (!File(entry).existsSync()) continue;
    for (final name in exportedNames(entry, includeInternal: false)) {
      names.add(name.full);
    }
  }
  return names;
}

String _base(String full) => full.split('(').first;

/// Every public name and the rows that claim it, as `name: rows`.
List<String> _coverageHits(NeedsMap data) {
  final hits = <String>[];
  for (final name in _publicNames().toList()..sort()) {
    final exact = [
      for (final row in data.rows)
        if ((row['members'] as List).contains(name)) row['row'] as String,
    ];
    final base = _base(name);
    final bases = [
      for (final row in data.rows)
        if ((row['members'] as List).contains(base)) row['row'] as String,
    ];
    final rows = exact.isNotEmpty ? exact : bases;
    if (rows.length != 1) {
      hits.add('$name: ${rows.isEmpty ? 'no row' : 'rows ${rows.join(', ')}'}');
    }
  }
  return hits;
}

/// Methods and named constructors of lib/src, with their doc comments as
/// lines: the call members guard 5 checks.
Map<String, List<String>> _callDocs() {
  final docs = <String, List<String>>{};
  for (final entry in parsedTree('lib/src').entries) {
    final path = entry.key;
    final unit = entry.value;
    final lines = File(path).readAsLinesSync();
    for (final declaration in unit.declarations) {
      final owner = switch (declaration) {
        ClassDeclaration() => declaration.namePart.typeName.lexeme,
        _ => null,
      };
      if (owner == null) continue;
      final body = declaration is ClassDeclaration
          ? (declaration.body is BlockClassBody
                ? (declaration.body as BlockClassBody).members
                : const <ClassMember>[])
          : const <ClassMember>[];
      for (final member in body) {
        String? key;
        int? offset;
        if (member is MethodDeclaration) {
          if (member.isGetter || member.isSetter) continue;
          key = '$owner.${member.name.lexeme}';
          offset = member.name.offset;
        } else if (member is ConstructorDeclaration) {
          final name = member.name?.lexeme;
          if (name == null || name.startsWith('_')) continue;
          key = '$owner.$name';
          offset = member.name!.offset;
        }
        if (key == null || offset == null) continue;
        final line = unit.lineInfo.getLocation(offset).lineNumber;
        final doc = <String>[];
        var i = line - 2;
        while (i >= 0) {
          final text = lines[i].trim();
          if (text.startsWith('@')) {
            i--;
            continue;
          }
          if (!text.startsWith('///')) break;
          doc.insert(0, text.substring(3).trim());
          i--;
        }
        if (doc.isNotEmpty) docs[key] = doc;
      }
    }
  }
  return docs;
}

/// The doc lines each call member of a row with `not_for` misses.
List<String> _notForHits(NeedsMap data) {
  final docs = _callDocs();
  final hits = <String>[];
  for (final row in data.rows) {
    final notFor = (row['not_for'] as List?) ?? const [];
    if (notFor.isEmpty) continue;
    final expected = [
      for (final entry in notFor)
        notForLine((entry as Map).cast<String, dynamic>(), data),
    ];
    for (final member in row['members'] as List) {
      final m = member as String;
      final callKey = _base(m);
      if (!docs.containsKey(callKey)) continue;
      final doc = docs[callKey]!;
      for (final line in expected) {
        if (!doc.contains(line)) {
          hits.add('${row['row']} $callKey: missing "$line"');
        }
      }
    }
  }
  return hits;
}

bool _statesANumber(String claim) => RegExp(
  r'(\b\d|\b(one|two|three|four|five|six|seven|eight|nine|ten|zero|single|once|twice|first|second)\b)',
  caseSensitive: false,
).hasMatch(claim);

final _vague = RegExp(
  r'\b(cheap|cheaply|fast|quick|quickly|light|lightweight|tiny|small|negligible)\b',
  caseSensitive: false,
);

/// The cost claims that state a number without a test that measures them, or
/// use a word that names no measure.
List<String> _costHits(NeedsMap data) {
  final tests = <String>[
    for (final file in Directory('test').listSync(recursive: true))
      if (file is File && file.path.endsWith('.dart')) file.readAsStringSync(),
  ];
  bool hasTest(String law) => tests.any((source) => source.contains(law));
  final hits = <String>[];
  for (final row in data.rows) {
    final cost = row['cost'];
    if (cost is! Map) continue;
    for (final entry in cost.entries) {
      final key = entry.key as String;
      final value = entry.value;
      final claim = value is Map ? value['claim'] as String : '$value';
      final where = '${row['row']}.$key';
      if (_vague.hasMatch(claim)) {
        hits.add('$where: "$claim" says nothing measurable');
      }
      if (value is Map) {
        final law = value['law'];
        if (law is! String || law.trim().isEmpty) {
          hits.add('$where: a bound must name the test that measures it');
        } else if (!hasTest(law)) {
          hits.add('$where: no test is named "$law"');
        }
      } else if (_statesANumber(claim)) {
        hits.add('$where: "$claim" states a number and names no test');
      }
    }
  }
  return hits;
}

void main() {
  test('guard 1: every public member is in exactly one row', () {
    final hits = _coverageHits(loadNeeds());
    expect(
      hits,
      isEmpty,
      reason: 'a member with no row or in two rows fails:\n${hits.join('\n')}',
    );
  });

  test('guard 2: needs are distinct and shorthands point at a row', () {
    final data = loadNeeds();
    final ids = data.byRow.keys.toSet();
    final hits = <String>[];
    final seen = <String, String>{};
    for (final row in data.rows) {
      final id = row['row'] as String;
      final shorthand = row['shorthand_of'] as String?;
      if (shorthand != null) {
        if (!ids.contains(shorthand)) {
          hits.add('$id: shorthand_of $shorthand is no row');
        }
        continue;
      }
      final need = row['need'] as String?;
      if (need == null || need.trim().isEmpty) {
        hits.add('$id: no need');
        continue;
      }
      final earlier = seen[need];
      if (earlier != null) {
        hits.add('$id: the same need as $earlier: "$need"');
      }
      seen[need] = id;
    }
    expect(hits, isEmpty, reason: hits.join('\n'));
  });

  test('guard 3: every need names a member, and no_api says why', () {
    final data = loadNeeds();
    final hits = <String>[];
    for (final row in data.rows) {
      final members = row['members'];
      if (members is! List || members.isEmpty) {
        hits.add('${row['row']}: a need with no member');
      }
    }
    final gapIds = <String>{};
    for (final gap in data.noApi) {
      final id = gap['id'] as String?;
      final need = gap['need'] as String?;
      final reason = gap['reason'] as String?;
      if (id == null || id.isEmpty) hits.add('no_api entry without an id');
      if (need == null || need.isEmpty) hits.add('$id: no_api without a need');
      if (reason == null || reason.isEmpty) {
        hits.add('$id: no_api without a reason');
      }
      if (id != null) gapIds.add(id);
    }
    for (final gap in ['G5', 'G6', 'G7', 'G8', 'G9']) {
      if (!gapIds.contains(gap)) hits.add('no_api lacks $gap');
    }
    expect(hits, isEmpty, reason: hits.join('\n'));
  });

  test('guard 4: every not_for use points at a row that exists', () {
    final data = loadNeeds();
    final ids = data.byRow.keys.toSet();
    final hits = <String>[];
    for (final row in data.rows) {
      for (final entry in (row['not_for'] as List?) ?? const []) {
        final use = (entry as Map)['use'];
        if (use != null && !ids.contains(use)) {
          hits.add('${row['row']}: use $use is no row');
        }
      }
    }
    expect(hits, isEmpty, reason: hits.join('\n'));
  });

  test(
    'guard 4b: no built row names a call of a row that is only promised',
    () {
      final data = loadNeeds();
      final promised = {
        for (final row in data.rows)
          if (row['ruled'] == true)
            for (final member in (row['members'] as List).cast<String>())
              member
                  .split('(')
                  .first
                  .split('.')
                  .firstWhere((part) => part != 'Cellar', orElse: () => member),
      };
      final hits = <String>[];
      for (final row in data.rows) {
        if (row['ruled'] == true) continue;
        final call = '${row['call']}';
        for (final name in promised) {
          if (RegExp('\\b${RegExp.escape(name)}\\b').hasMatch(call)) {
            hits.add('${row['row']}: $name is not built');
          }
        }
      }
      expect(hits, isEmpty, reason: hits.join('\n'));
    },
  );

  test('guard 5: each call member doc comment holds its row not_for lines', () {
    final hits = _notForHits(loadNeeds());
    expect(
      hits,
      isEmpty,
      reason:
          'the doc comments of call members hold one line per not_for entry:\n'
          '${hits.join('\n')}',
    );
  });

  test('guard 6: every README chooser row can be printed from the yaml', () {
    final problems = needsProblems(loadNeeds());
    expect(problems, isEmpty, reason: problems.join('\n'));
  });

  for (final block in generatedBlocks) {
    test('guard 6: README block $block is generated from tool/needs.yaml', () {
      final readme = File('README.md').readAsStringSync();
      final begin = needsBegin(block);
      final end = needsEnd(block);
      final start = readme.indexOf(begin);
      final stop = readme.indexOf(end);
      expect(start, greaterThanOrEqualTo(0), reason: 'README lacks $begin');
      expect(stop, greaterThan(start), reason: 'README lacks $end');
      expect(
        readme.indexOf(begin, start + 1),
        -1,
        reason: 'README holds more than one $block block',
      );
      final actual = readme.substring(start + begin.length, stop).trim();
      expect(
        actual,
        renderBlock(loadNeeds(), block).trim(),
        reason: 'run dart run tool/needs.dart to regenerate the README blocks',
      );
    });
  }

  test('guard 7: a cost claim that states a number names its test', () {
    final hits = _costHits(loadNeeds());
    expect(hits, isEmpty, reason: hits.join('\n'));
  });
}
