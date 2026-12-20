// vm-only: reads lib, example and the READMEs with dart:io.
@TestOn('vm')
library;

import 'dart:io';

import 'package:test/test.dart';

/// Law 13 of the part-store kit: no default stack, no
/// example and no README snippet builds a `PartStoreBackend` over the
/// file-system backend or the IndexedDB backend. A store the application
/// already hands cellar (`FileSystemBackend`, `IndexedDbBackend`) holds a
/// large value itself, so the kit is offered only for a store that caps a
/// value's size.
const _engine = 'PartStoreBackend';

/// The engine's own declaration file; its constructor signature is not a
/// build of the engine over anything.
const _engineSource = 'lib/src/backends/part_store/part_store_backend.dart';

/// A forbidden backing named in an argument or a local binding.
final _forbidden = RegExp(
  r'FileSystemBackend|FileSystemPartStore|IndexedDbBackend|IndexedDbPartStore|IndexedDBPartStore|IndexedDBBackend',
);

/// Every Dart file under [root] with its text, path relative to the tree.
Map<String, String> _dartFiles(String root) {
  final out = <String, String>{};
  if (!Directory(root).existsSync()) return out;
  for (final entity in Directory(root).listSync(recursive: true)) {
    final path = entity.path.replaceAll(r'\', '/');
    if (entity is! File || !path.endsWith('.dart')) continue;
    if (path.contains('/.dart_tool/')) continue;
    out[path] = entity.readAsStringSync();
  }
  return out;
}

/// The Dart code of each fenced block in a markdown file, with its first
/// line, path relative to the tree.
List<(String, String)> _markdownBlocks(String path) {
  final file = File(path);
  if (!file.existsSync()) return const [];
  final out = <(String, String)>[];
  final lines = file.readAsLinesSync();
  String? fence;
  var start = 0;
  final block = StringBuffer();
  for (var i = 0; i < lines.length; i++) {
    final line = lines[i];
    if (fence == null) {
      final match = RegExp(r'^\s*```(\w*)').firstMatch(line);
      if (match != null && (match.group(1) == '' || match.group(1) == 'dart')) {
        fence = line;
        start = i + 2;
        block.clear();
      }
      continue;
    }
    if (line.trimLeft().startsWith('```')) {
      final text = block.toString();
      if (text.contains(_engine)) {
        out.add(('$path:$start', text));
      }
      fence = null;
      continue;
    }
    block.writeln(line);
  }
  return out;
}

/// The argument text inside the parenthesis that opens at [open].
String _callArguments(String text, int open) {
  var depth = 0;
  for (var i = open; i < text.length; i++) {
    final char = text.codeUnitAt(i);
    if (char == 0x28) depth++;
    if (char == 0x29) {
      depth--;
      if (depth == 0) return text.substring(open + 1, i);
    }
  }
  return text.substring(open + 1);
}

/// The identifier passed to `store:` in [args], if a plain one.
String? _storeIdentifier(String args) {
  final match = RegExp(r'\bstore:\s*([A-Za-z_][A-Za-z0-9_]*)').firstMatch(args);
  return match?.group(1);
}

/// Whether [identifier] is bound to a forbidden expression in [text].
bool _boundToForbidden(String text, String identifier) => RegExp(
  r'\b' +
      RegExp.escape(identifier) +
      r'\s*=\s*[^;]{0,160}(?:FileSystem|IndexedDb|IndexedDB)',
).hasMatch(text);

/// Every build of the engine in [text] whose store is the file system or
/// IndexedDB, as `where: PartStoreBackend(...args...)`.
List<String> _engineBuilds(String where, String text) {
  final hits = <String>[];
  final calls = RegExp(r'\b' + _engine + r'\s*\(').allMatches(text);
  for (final call in calls) {
    final open = text.indexOf('(', call.start);
    final args = _callArguments(text, open);
    final store = _storeIdentifier(args);
    final named = _forbidden.hasMatch(args);
    final bound = store != null && _boundToForbidden(text, store);
    if (named || bound) {
      final line = '\n'.allMatches(text.substring(0, call.start)).length + 1;
      hits.add('$where:$line: $args');
    }
  }
  return hits;
}

void main() {
  test('no default stack, example or README snippet builds PartStoreBackend '
      'over the file system or IndexedDB', () {
    final hits = <String>[];
    for (final entry in _dartFiles('lib').entries) {
      if (entry.key == _engineSource) continue;
      hits.addAll(_engineBuilds(entry.key, entry.value));
    }
    for (final root in ['example', 'test/byob_example']) {
      for (final entry in _dartFiles(root).entries) {
        hits.addAll(_engineBuilds(entry.key, entry.value));
      }
    }
    for (final path in ['README.md', 'example/README.md']) {
      for (final (where, block) in _markdownBlocks(path)) {
        hits.addAll(_engineBuilds(where, block));
      }
    }
    expect(
      hits,
      isEmpty,
      reason:
          'a FileSystemBackend or IndexedDbBackend holds a large value itself; '
          'the part-store kit is only for a store that caps one:\n'
          '${hits.join('\n')}',
    );
  });
}
