// vm-only: runs `dart pub publish --dry-run` and reads the archive tree it prints.
@TestOn('vm')
library;

import 'dart:io';

import 'package:test/test.dart';

/// The top-level entries of the published archive, and nothing else. A new
/// folder at the root of the package is shipped to every consumer until it is
/// named in `.pubignore`, so each addition is a red diff in this list.
const _archiveEntries = {
  'CHANGELOG.md',
  'CHANGELOG.pre.md',
  'CONTRIBUTING.md',
  'LICENSE',
  'README.md',
  'SECURITY.md',
  'analysis_options.yaml',
  'assets',
  'example',
  'lib',
  'pubspec.yaml',
};

/// A top-level line of the archive tree pub prints: a branch glyph at the
/// start of the line, then the name and an optional size. Nested entries sit
/// under a `│` or a space, so they do not match.
final _topLevel = RegExp(r'^[├└]── (\S+)(?: \(.*\))?$');

void main() {
  test('the published archive holds exactly the entries listed here', () {
    final result = Process.runSync(Platform.resolvedExecutable, [
      'pub',
      'publish',
      '--dry-run',
    ]);
    final output = '${result.stdout}\n${result.stderr}';
    final entries = [
      for (final line in output.split('\n'))
        if (_topLevel.firstMatch(line) case final match?) match.group(1)!,
    ];
    expect(
      entries,
      isNotEmpty,
      reason: 'pub printed no archive tree; its output was:\n$output',
    );

    final extra = entries.where((name) => !_archiveEntries.contains(name));
    final missing = _archiveEntries.where((name) => !entries.contains(name));
    expect(
      extra,
      isEmpty,
      reason:
          'in the archive but not listed in this guard, so add it to '
          '.pubignore: ${extra.join(', ')}',
    );
    expect(
      missing,
      isEmpty,
      reason:
          'listed in this guard but not in the archive: '
          '${missing.join(', ')}',
    );
  });
}
