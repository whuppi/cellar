/// The drift code the README quotes is the code that compiles. Every file of
/// `test/readme_drift/lib/` is quoted once in README.md, under a marker line
/// `<!-- readme-drift: lib/<file> -->`, in a dart fence that holds the file's
/// text exactly; a marker naming no file, or a file with no block, fails.
library;

import 'dart:io';

import 'package:test/test.dart';

const _root = 'test/readme_drift/lib';

/// The text of each fenced block that follows a `readme-drift` marker, keyed
/// by the file the marker names.
Map<String, List<String>> _blocksOf(List<String> readme) {
  final blocks = <String, List<String>>{};
  final marker = RegExp(r'^<!-- readme-drift: lib/([\w.]+) -->$');
  for (var i = 0; i < readme.length; i++) {
    final match = marker.firstMatch(readme[i]);
    if (match == null) continue;
    final file = match.group(1)!;
    expect(
      readme[i + 1],
      '```dart',
      reason: 'the marker for $file is followed by a dart fence',
    );
    final body = <String>[];
    var j = i + 2;
    while (j < readme.length && readme[j] != '```') {
      body.add(readme[j]);
      j++;
    }
    expect(blocks.containsKey(file), isFalse, reason: '$file is quoted once');
    blocks[file] = body;
    i = j;
  }
  return blocks;
}

void main() {
  test('each drift block in the README equals its file', () {
    final files = [
      for (final entity in Directory(_root).listSync())
        if (entity is File && entity.path.endsWith('.dart'))
          entity.uri.pathSegments.last,
    ]..sort();
    expect(files, isNotEmpty);

    final readme = File('README.md').readAsLinesSync();
    final blocks = _blocksOf(readme);

    expect(
      blocks.keys.toList()..sort(),
      files,
      reason: 'every marker names a file of lib/, and every file is quoted',
    );
    for (final file in files) {
      final text = File('$_root/$file').readAsLinesSync();
      expect(
        blocks[file],
        text,
        reason: 'the README block of $file is the file, line for line',
      );
    }
  });
}
