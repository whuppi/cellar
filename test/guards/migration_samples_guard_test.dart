// The guide's samples. Each Before is the 1.0.0 code a user has and names only
// 1.0.0 names; each After names only 2.0.0 names and compiles against lib/. The
// Before samples compile against the 1.0.0 tag in `make migration-before`.
library;

import 'dart:io';

import 'package:test/test.dart';

import '../../tool/compat/migration_samples.dart';
import 'api_surface.dart';

const _headLibraries = [
  'lib/cellar.dart',
  'lib/backend.dart',
  'lib/testing.dart',
];
const _releaseLibraries = [
  'lib/cellar.dart',
  'lib/cellar_lowlevel.dart',
  'lib/testing.dart',
];
const _afterDir = '.dart_tool/migration_samples/after';

/// The identifiers the public names of [entries] (relative to [root]) are read
/// by, the names that exist in them, and the public name each comes from.
Map<String, String> _identifiers(String root, List<String> entries) {
  final out = <String, String>{};
  for (final entry in entries) {
    final path = '$root/$entry';
    if (!File(path).existsSync()) continue;
    for (final name in exportedNames(path)) {
      out.putIfAbsent(name.identifier, () => name.full);
    }
  }
  return out;
}

/// The names a sample's own code uses: its identifiers, without comments, string
/// text (but with the expressions inside `${…}`), the names it declares itself
/// and the names the prelude declares.
Set<String> _sampleNames(String sample, String prelude) {
  final text = sample
      .replaceAll(RegExp(r'/\*[\s\S]*?\*/'), ' ')
      .replaceAll(RegExp(r'//[^\n]*'), ' ')
      .replaceAllMapped(
        RegExp(
          r"'(?:[^'\\\n]|\\.)*'|"
          r'"(?:[^"\\\n]|\\.)*"',
        ),
        (m) =>
            ' ${[for (final i in RegExp(r'\$\{([^}]*)\}').allMatches(m.group(0)!)) i.group(1)!].join(' ')} ',
      );
  final declared = {
    for (final m in RegExp(r'\bclass\s+(\w+)').allMatches(text)) m.group(1)!,
    for (final m in RegExp(
      r'\b(?:final|var|const|late)\s+(?:[\w<>?, ]+\s+)?(\w+)\s*[=;]',
    ).allMatches(text))
      m.group(1)!,
  };
  final preludeNames = {
    for (final m in RegExp(r'\w+').allMatches(prelude)) m.group(0)!,
  };
  return {
    for (final m in RegExp(r'[A-Za-z]\w*').allMatches(text))
      if (!declared.contains(m.group(0)) && !preludeNames.contains(m.group(0)))
        m.group(0)!,
  };
}

String _preludeOf(MigrationSample sample) => File(
  'tool/compat/migration_prelude_api_${sample.side == 'before' ? 1 : 2}.dart.in',
).readAsStringSync();

void main() {
  final samples = guideSamples('.');

  test('every sample fence names its pair, and every pair has a Before and an After', () {
    final findings = <String>[];
    final sides = <String, Set<String>>{};
    for (final s in samples) {
      if (s.id.isEmpty) {
        findings.add('line ${s.line}: the ${s.side} fence names no id');
        continue;
      }
      if (s.fenceSide != s.side) {
        findings.add(
          'line ${s.line}: labelled ${s.side}, its fence says ${s.fenceSide}:${s.id}',
        );
      }
      sides.putIfAbsent(s.id, () => {}).add(s.side);
    }
    for (final entry in sides.entries) {
      if (entry.value.length != 2) {
        findings.add('id ${entry.key}: only ${entry.value.join(' and ')}');
      }
    }
    expect(findings, isEmpty, reason: findings.join('\n'));
  });

  test(
    'a Before names no 2.0.0-only name, and an After no 1.0.0-only name',
    () {
      final headNames = _identifiers('.', _headLibraries);
      final releaseNames = _identifiers(releaseRoot(), _releaseLibraries);
      final findings = <String>[];
      for (final s in samples) {
        final prelude = _preludeOf(s);
        final names = _sampleNames(s.body.join('\n'), prelude);
        final List<String> flagged;
        if (s.side == 'before') {
          flagged = [
            for (final n in names)
              if (headNames.containsKey(n) && !releaseNames.containsKey(n))
                '$n (${headNames[n]}, not in 1.0.0)',
          ];
        } else {
          flagged = [
            for (final n in names)
              if (releaseNames.containsKey(n) && !headNames.containsKey(n))
                '$n (${releaseNames[n]}, only in 1.0.0)',
          ];
        }
        for (final name in flagged..sort()) {
          findings.add('docs/MIGRATION.md:${s.line} (${s.key}) names $name');
        }
      }
      expect(findings, isEmpty, reason: findings.join('\n'));
    },
  );

  test('every After compiles against lib/', () {
    final dir = Directory(_afterDir);
    if (dir.existsSync()) dir.deleteSync(recursive: true);
    final prelude = File('tool/compat/migration_prelude_api_2.dart.in')
        .readAsStringSync();
    final byName = <String, MigrationSample>{};
    final paths = <String>[];
    for (final s in samples.where((s) => s.side == 'after')) {
      final path = '$_afterDir/${sampleFileName(s)}';
      byName[path.split('/').last] = s;
      paths.add(path);
    }
    writeSamples(
      samples: samples,
      side: 'after',
      prelude: prelude,
      dir: _afterDir,
    );
    final run = Process.runSync(Platform.resolvedExecutable, [
      'analyze',
      '--format=machine',
      ...paths,
    ]);
    final findings = <String>[];
    for (final line in (run.stdout as String).split('\n')) {
      final f = line.split('|');
      if (f.length < 8 || f[0] != 'ERROR') continue;
      final file = f[3].split('/').last;
      final s = byName[file];
      final where = s == null ? file : 'docs/MIGRATION.md:${s.line} (${s.key})';
      findings.add('$where line ${f[4]}: [${f[2]}] ${f.sublist(7).join('|')}');
    }
    expect(findings, isEmpty, reason: findings.join('\n'));
  });
}
