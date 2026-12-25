/// The drift code the README shows is the code that compiles. Every file of
/// `test/readme_drift/lib/` is either quoted once in README.md, under a marker
/// line `<!-- readme-drift: lib/<file> -->`, in a dart fence that holds the
/// file's text exactly, or linked from README.md as
/// `test/readme_drift/lib/<file>`. A marker naming no file, a file that is
/// neither quoted nor linked, and a link into the folder whose file does not
/// exist all fail.
library;

import 'dart:io';

import 'package:test/test.dart';

const _root = 'test/readme_drift/lib';
const _linkPrefix = '$_root/';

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

/// The file name of each link in README.md, outside its code fences, whose
/// target is inside `test/readme_drift/lib/`. The anchor of a link is cut off.
List<String> _linkedFilesOf(List<String> readme) {
  final files = <String>[];
  var inFence = false;
  for (final line in readme) {
    if (line.startsWith('```')) {
      inFence = !inFence;
      continue;
    }
    if (inFence) continue;
    for (final match in RegExp(r'\]\(([^)\s]+)\)').allMatches(line)) {
      final target = match.group(1)!.split('#').first;
      if (target.startsWith(_linkPrefix)) {
        files.add(target.substring(_linkPrefix.length));
      }
    }
  }
  return files;
}

List<String> _driftFiles() => [
  for (final entity in Directory(_root).listSync())
    if (entity is File && entity.path.endsWith('.dart'))
      entity.uri.pathSegments.last,
]..sort();

void main() {
  test('each drift block in the README equals its file', () {
    final files = _driftFiles();
    expect(files, isNotEmpty);

    final readme = File('README.md').readAsLinesSync();
    final blocks = _blocksOf(readme);

    for (final file in blocks.keys) {
      expect(files, contains(file), reason: 'the marker $file names no file');
    }
    for (final file in blocks.keys) {
      final text = File('$_root/$file').readAsLinesSync();
      expect(
        blocks[file],
        text,
        reason: 'the README block of $file is the file, line for line',
      );
    }
  });

  test('every drift file is quoted once or linked from the README', () {
    final files = _driftFiles();
    final readme = File('README.md').readAsLinesSync();
    final quoted = _blocksOf(readme).keys.toSet();
    final linked = _linkedFilesOf(readme).toSet();
    final neither = [
      for (final file in files)
        if (!quoted.contains(file) && !linked.contains(file)) file,
    ];
    expect(
      neither,
      isEmpty,
      reason: 'quote or link from README.md: ${neither.join(', ')}',
    );
  });

  test('every link into the drift folder names a file that exists', () {
    final readme = File('README.md').readAsLinesSync();
    final missing = [
      for (final file in _linkedFilesOf(readme))
        if (!File('$_root/$file').existsSync()) file,
    ];
    expect(
      missing,
      isEmpty,
      reason: 'the README links to no file of $_root: ${missing.join(', ')}',
    );
  });
}
