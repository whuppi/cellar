// A path a doc names in backticks exists. The docs are README.md, the other
// docs, CONTRIBUTING, SECURITY and the example's README; a path is one under
// lib/, test/, tool/ or .github/, with its `:line` or `#anchor` cut off. A name
// with a wildcard, a brace, a placeholder or a space is not a path and is not
// checked. A link to a file of the repository leads to one, and the README names
// every file that holds a sample.
library;

import 'dart:io';

import 'package:test/test.dart';

const _roots = ['lib/', 'test/', 'tool/', '.github/'];
const _notPaths = ['*', '{', '<', '…', '...', r'$', ' '];

List<String> _docs() => [
  for (final entity in Directory('docs').listSync())
    if (entity is File && entity.path.endsWith('.md')) entity.path,
  'README.md',
  'CONTRIBUTING.md',
  'SECURITY.md',
  'example/README.md',
  'README.md',
]..sort();

/// The path a backticked span names, or null when the span names no path.
String? _pathOf(String span) {
  var path = span.replaceFirst(RegExp(r':\d+(-\d+)?$'), '');
  final hash = path.indexOf('#');
  if (hash >= 0) path = path.substring(0, hash);
  if (!_roots.any(path.startsWith)) return null;
  if (_notPaths.any(path.contains)) return null;
  return path;
}

bool _exists(String path) => path.endsWith('/')
    ? Directory(path).existsSync()
    : File(path).existsSync() || Directory(path).existsSync();

const _samples = 'test/doc_samples';

/// The file a fence of the README quotes.
final _source = RegExp(r'^```dart @example /([^#\s]+)');

/// Each link of [doc] to a file of the repository, outside its fences: its line
/// and its path from the root, with its anchor cut off.
Iterable<(int, String)> _linksOf(String doc) sync* {
  var inFence = false;
  final lines = File(doc).readAsLinesSync();
  for (var i = 0; i < lines.length; i++) {
    if (lines[i].startsWith('```')) {
      inFence = !inFence;
      continue;
    }
    if (inFence) continue;
    for (final m in RegExp(r'\]\(([^)\s]+)\)').allMatches(lines[i])) {
      final target = Uri.parse(m.group(1)!);
      if (target.hasScheme || target.path.isEmpty) continue;
      yield (i + 1, Uri.parse(doc).resolveUri(target).path);
    }
  }
}

void main() {
  test('every path a doc names in backticks exists', () {
    final findings = <String>[];
    for (final doc in _docs()) {
      var inFence = false;
      final lines = File(doc).readAsLinesSync();
      for (var i = 0; i < lines.length; i++) {
        final line = lines[i];
        if (line.startsWith('```')) {
          inFence = !inFence;
          continue;
        }
        if (inFence) continue;
        for (final m in RegExp(r'`([^`]+)`').allMatches(line)) {
          final path = _pathOf(m.group(1)!);
          if (path == null || _exists(path)) continue;
          findings.add('$doc:${i + 1}: `$path` does not exist');
        }
      }
    }
    expect(findings, isEmpty, reason: findings.join('\n'));
  });

  test('every file of the repository a doc links to exists', () {
    final findings = <String>[];
    for (final doc in _docs()) {
      for (final (line, target) in _linksOf(doc)) {
        if (_exists(target)) continue;
        findings.add('$doc:$line: the link to $target leads nowhere');
      }
    }
    expect(findings, isEmpty, reason: findings.join('\n'));
  });

  test('the README quotes or links every file of test/doc_samples/', () {
    final named = {
      for (final (_, target) in _linksOf('README.md')) target,
      for (final line in File('README.md').readAsLinesSync())
        if (_source.firstMatch(line)?.group(1) case final path?) path,
    };
    final files = [
      for (final entity in Directory(_samples).listSync(recursive: true))
        if (entity is File && entity.path.endsWith('.dart'))
          entity.path.replaceAll(r'\', '/'),
    ].where((path) => !path.contains('/.dart_tool/'));
    expect(files, isNotEmpty);
    expect(files.where((path) => !named.contains(path)), isEmpty);
  });
}
