// vm-only: runs the words guard of whuppi/ci over the docs, through dart:io.
@TestOn('vm')
library;

import 'dart:io';

import 'package:test/test.dart';

import 'api_surface.dart';

/// The say of the platform row of tool/doc_words.tsv.
const _platformSay = 'name the need; a platform only in an example';

/// The library and every file it exports, computed from its export lines, so
/// a new export is checked without a second list.
List<String> libraryFiles() {
  final library = File('lib/cellar.dart').readAsLinesSync();
  final exported = <String>{
    for (final line in library)
      if (line.trimLeft().startsWith('export ') && line.contains("'src/"))
        RegExp(r"'(src/[^']+)'").firstMatch(line)!.group(1)!,
  };
  final sources = exported.map((path) => 'lib/$path').toList()..sort();
  return ['lib/cellar.dart', ...sources];
}

/// The words guard's output for [files]: one `path:line: "match": say …` line
/// per hit, in the order the guard prints them. It runs as `make` runs it, from
/// the tree `tool/ci_tool.sh` pins.
Future<List<String>> wordHits(List<String> files) async {
  final result = await Process.run('bash', [
    'tool/ci_tool.sh',
    'tool/words_guard.sh',
    '--table',
    'tool/doc_words.tsv',
    ...files,
  ]);
  if (result.exitCode > 1) {
    fail('the words guard failed: ${result.stderr}');
  }
  return [
    for (final line in (result.stdout as String).split('\n'))
      if (RegExp(r'^\S[^:]*:\d+: ').hasMatch(line)) line,
  ];
}

/// The lines of a doc paragraph that begins "For example" or "Example:": a
/// paragraph is the run of `///` lines between two empty `///` lines.
Set<int> exampleLines(List<String> lines) {
  final out = <int>{};
  var start = -1;
  for (var i = 0; i <= lines.length; i++) {
    final text = i < lines.length ? lines[i].trimLeft() : '';
    final content = text.startsWith('///') ? text.substring(3).trim() : '';
    if (content.isNotEmpty) {
      if (start < 0) start = i;
      continue;
    }
    if (start >= 0) {
      final first = lines[start].trimLeft().substring(3).trim();
      if (first.startsWith('For example') || first.startsWith('Example:')) {
        out.addAll([for (var j = start; j < i; j++) j]);
      }
    }
    start = -1;
  }
  return out;
}

/// The platform hits of the library files that are not in an example
/// paragraph.
Future<List<String>> platformHits() async {
  final hits = await wordHits(libraryFiles());
  final kept = <String>[];
  final examples = <String, Set<int>>{};
  for (final hit in hits) {
    if (!hit.endsWith(_platformSay)) {
      kept.add(hit);
      continue;
    }
    final parts = hit.split(':');
    final path = parts[0];
    final line = int.parse(parts[1]) - 1;
    final marked = examples.putIfAbsent(
      path,
      () => exampleLines(File(path).readAsLinesSync()),
    );
    if (!marked.contains(line)) kept.add(hit);
  }
  return kept;
}

/// The platform words the library's docs carry outside an example paragraph, as
/// `path:line: "word"`, one per match, each with [_platformSay] after it. Every
/// doc names its need; a platform word lives only in an example paragraph. A
/// line is never added here.
const _platformHits = <String>[];

/// The confessions the docs carry today, in the library and in README: none.
/// A line is never added here.
const _confessions = <String>[];

void main() {
  test(
    'the public docs confess no half feature, and a platform word in a lib doc '
    'is in an example',
    () async {
      final found = [
        ...await platformHits(),
        for (final hit in await wordHits(['README.md']))
          if (!hit.endsWith(_platformSay)) hit,
      ];
      expect(
        found,
        unorderedEquals([
          for (final hit in _platformHits) '$hit: say $_platformSay',
          ..._confessions,
        ]),
        reason:
            'the doc hits must be exactly the expected list, which stage 2 '
            'empties:\n${found.join('\n')}',
      );
    },
  );

  test('no public identifier carries a word tool/doc_words.tsv refuses', () {
    final rows = <(String, String)>[];
    for (final line in File('tool/doc_words.tsv').readAsLinesSync()) {
      if (line.isEmpty || line.startsWith('#')) continue;
      final cells = line.split('\t');
      rows.add((cells[0], cells[1]));
    }
    final allowed = <String>{};
    for (final file in Directory('lib').listSync(recursive: true)) {
      if (file is! File || !file.path.endsWith('.dart')) continue;
      for (final line in file.readAsLinesSync()) {
        if (!RegExp(r'words-ok:\s*\S').hasMatch(line)) continue;
        for (final m in RegExp(r'[A-Za-z_][A-Za-z0-9_]*').allMatches(line)) {
          final word = m.group(0)!;
          if (rows.any(
            (row) => RegExp(row.$1, caseSensitive: false).hasMatch(word),
          )) {
            allowed.add(word);
          }
        }
      }
    }
    final names = <String>{};
    for (final entry in ['lib/cellar.dart', 'lib/backend.dart']) {
      for (final name in exportedNames(entry)) {
        names.add(name.full);
      }
    }
    final hits = <String>[];
    for (final name in names.toList()..sort()) {
      for (final (pattern, say) in rows) {
        for (final m in RegExp(
          pattern,
          caseSensitive: false,
        ).allMatches(name)) {
          final matched = m.group(0)!;
          if (allowed.any(
            (word) => RegExp(
              '\\b${RegExp.escape(word)}\\b',
              caseSensitive: false,
            ).hasMatch(matched),
          )) {
            continue;
          }
          hits.add('$name: "$matched": say $say');
        }
      }
    }
    expect(
      hits,
      isEmpty,
      reason:
          'public identifiers use the concepts word, not its refused synonyms:\n'
          '${hits.join('\n')}',
    );
  });
}
