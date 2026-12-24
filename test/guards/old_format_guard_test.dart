// vm-only: reads lib and the allowed table with dart:io.
@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

/// G1: no version word and no old-layout string in lib/ outside every
/// `from_N/` folder and the record codecs.
///
/// The refused words are the version words (`1.0.0`, `version one`,
/// `versionOne`, `\bv1\b`, `legacy`, `older version`, `earlier cellar`), the
/// removed public name `ChunkedBackend` (and anything built from it), and the
/// old layout words (`__manifest`, `__man`, `__g`, `__c` inside an
/// identifier). "chunk" is not among them: the encryption layer's units are
/// chunks by their own name. The old store-name literal `'files'` is covered
/// by wall 2 (test/guards/format_walls_guard_test.dart), derived from the
/// from_N/*_names.dart constants, so this guard no longer hand-lists it.
///
/// A comment block is joined before it is matched, so a phrase split across
/// two comment lines is caught.
const _allowedPath = 'tool/old_format_allowed.tsv';

final _versionWords = RegExp(
  r'(?<![\w.])1\.0\.0(?![\w.])|\bversion one\b|\bversionOne\b|\bv1\b|'
  r'\blegacy\b|\bolder version\b|\bearlier cellar\b',
  caseSensitive: false,
);

final _oldPublicName = RegExp(r'\bChunkedBackend(?!Upgrade\b)[A-Za-z0-9_]*');

final _oldLayoutWord = RegExp(
  r'[A-Za-z0-9_/]*__(?:manifest|man|g|c)[A-Za-z0-9_/]*',
);

/// One hit of the scan: the file, its 1-based line, the matched word and the
/// line's text.
typedef Hit = ({String path, int line, String word, String text});

/// One allowed entry: path, token, reason.
typedef Allowed = ({String path, String token, String reason});

List<Allowed> _allowed() {
  final file = File(_allowedPath);
  if (!file.existsSync()) return const [];
  final out = <Allowed>[];
  for (final raw in file.readAsLinesSync()) {
    final line = raw.trim();
    if (line.isEmpty || line.startsWith('#')) continue;
    final parts = raw.split('\t');
    if (parts.length != 3) {
      fail('allowed entry must have three tab-separated columns: $raw');
    }
    out.add((path: parts[0], token: parts[1], reason: parts[2]));
  }
  return out;
}

final _fromLayoutFolder = RegExp(r'/from_\d+/');

/// The record codecs hold every shape a record ever had, old words included.
const _codecs = {
  'lib/src/backends/file_system/format/sidecar.dart',
  'lib/src/backends/indexed_db/format/indexed_db_record.dart',
  'lib/src/decorators/encrypted/encrypted_geometry.dart',
};

/// The spec layer declares every format's names and old words on purpose, so
/// it is exempt with the frozen reader folders and the codecs.
bool _isOldLayout(String path) =>
    _fromLayoutFolder.hasMatch(path) ||
    _codecs.contains(path) ||
    path.startsWith('lib/src/format/');

/// Every hit of the G1 scan in one source file. A contiguous block of pure
/// comment lines is joined with spaces before its patterns are matched, so a
/// phrase broken across lines is one phrase again; each hit keeps the line
/// where its word begins.
List<Hit> scanSource(String path, String source) {
  final lines = const LineSplitter().convert(source);
  final hits = <Hit>[];
  final seen = <(int, String)>{};

  void addHit(int lineIndex, String word) {
    if (word.trim().isEmpty) return;
    if (!seen.add((lineIndex, word))) return;
    hits.add((
      path: path,
      line: lineIndex + 1,
      word: word,
      text: lines[lineIndex],
    ));
  }

  void scanLine(String text, int lineIndex) {
    for (final m in _versionWords.allMatches(text)) {
      addHit(lineIndex, m.group(0)!);
    }
    for (final m in _oldPublicName.allMatches(text)) {
      addHit(lineIndex, m.group(0)!);
    }
    for (final m in _oldLayoutWord.allMatches(text)) {
      addHit(lineIndex, m.group(0)!);
    }
  }

  var i = 0;
  while (i < lines.length) {
    if (!lines[i].trimLeft().startsWith('//')) {
      scanLine(lines[i], i);
      i++;
      continue;
    }
    final parts = <String>[];
    final partLine = <int>[];
    final partStart = <int>[];
    var offset = 0;
    while (i < lines.length && lines[i].trimLeft().startsWith('//')) {
      final content = lines[i].replaceFirst(RegExp(r'^\s*//+'), '').trim();
      if (content.isNotEmpty) {
        parts.add(content);
        partLine.add(i);
        partStart.add(offset);
        offset += content.length + 1;
      }
      i++;
    }
    if (parts.isEmpty) continue;
    final block = parts.join(' ');
    int lineOf(int position) {
      var at = partLine.first;
      for (var k = 0; k < partStart.length; k++) {
        if (partStart[k] <= position) {
          at = partLine[k];
        } else {
          break;
        }
      }
      return at;
    }

    for (final m in _versionWords.allMatches(block)) {
      addHit(lineOf(m.start), m.group(0)!);
    }
    for (final m in _oldPublicName.allMatches(block)) {
      addHit(lineOf(m.start), m.group(0)!);
    }
    for (final m in _oldLayoutWord.allMatches(block)) {
      addHit(lineOf(m.start), m.group(0)!);
    }
  }

  hits.sort((a, b) {
    final byPath = a.path.compareTo(b.path);
    if (byPath != 0) return byPath;
    final byLine = a.line.compareTo(b.line);
    return byLine != 0 ? byLine : a.word.compareTo(b.word);
  });
  return hits;
}

/// Every hit of the G1 scan over lib/, outside every `from_N/` folder.
List<Hit> scan() {
  final hits = <Hit>[];
  for (final entity in Directory('lib').listSync(recursive: true)) {
    final path = entity.path.replaceAll(r'\', '/');
    if (entity is! File || !path.endsWith('.dart')) continue;
    if (_isOldLayout(path)) continue;
    hits.addAll(scanSource(path, entity.readAsStringSync()));
  }
  hits.sort((a, b) {
    final byPath = a.path.compareTo(b.path);
    if (byPath != 0) return byPath;
    final byLine = a.line.compareTo(b.line);
    return byLine != 0 ? byLine : a.word.compareTo(b.word);
  });
  return hits;
}

void main() {
  test('a version phrase split over two comment lines is found', () {
    const sample = '''
// an earlier
// cellar build left this record
final value = 1;
''';
    final hits = scanSource('lib/src/example.dart', sample);
    expect(
      hits.map((hit) => hit.word),
      contains('earlier cellar'),
      reason: 'the two comment lines are one phrase',
    );
    expect(hits.single.line, 1);
  });

  test('no version word or old-layout string in lib/ outside from_N/ and '
      'the codecs', () {
    final allowed = _allowed();
    final hits = scan();
    final unmatched = <Hit>[];
    final used = <Allowed>{};
    for (final hit in hits) {
      final match = allowed.where(
        (a) =>
            a.path == hit.path &&
            (hit.word == a.token || hit.word.contains(a.token)),
      );
      if (match.isEmpty) {
        unmatched.add(hit);
      } else {
        used.add(match.first);
      }
    }
    final stale = [
      for (final a in allowed)
        if (!used.contains(a)) a,
    ];
    expect(
      unmatched,
      isEmpty,
      reason:
          'the true set of old-format words and layout strings outside '
          'from_N/ and the codecs:\n'
          '${[for (final h in unmatched) '${h.path}:${h.line}: "${h.word}": ${h.text.trim()}'].join('\n')}',
    );
    expect(
      stale,
      isEmpty,
      reason:
          'allowed entries that matched nothing (remove them):\n'
          '${[for (final a in stale) '${a.path}: ${a.token}'].join('\n')}',
    );
  });
}
