// Compares the fixture lock with the last release that shipped it.
//
// Wall 7 reads test/fixtures/stores/lock.sha256 at the newest v* tag that holds
// the lock. Before any tag holds it, there is nothing to compare with. The CI
// row fetches full history and tags (fetch-depth: 0 in .github/row-steps.yml).
library;

import 'dart:io';

final List<String> _tags = () {
  final result = Process.runSync('git', [
    'tag',
    '--list',
    'v*',
    '--sort=-v:refname',
  ]);
  if (result.exitCode != 0) {
    throw StateError('git tag failed: ${result.stderr}');
  }
  return [
    for (final line in (result.stdout as String).split('\n'))
      if (line.trim().isNotEmpty) line.trim(),
  ];
}();

/// Every v* tag, newest first by semantic-version order.
List<String> releaseTags() => List.unmodifiable(_tags);

/// The ref the fixture lock is compared with: the newest v* tag that holds the
/// lock, or null when no tag holds it.
String? fixtureLockBaseline() {
  for (final tag in _tags) {
    if (fileAtTag(tag, 'test/fixtures/stores/lock.sha256') != null) return tag;
  }
  return null;
}

/// The bytes of [path] at [ref], or null when the ref has no such file.
String? fileAtTag(String ref, String path) {
  final result = Process.runSync('git', ['show', '$ref:$path']);
  if (result.exitCode != 0) return null;
  return result.stdout as String;
}

/// Every file under [folder] at [ref], or empty when the ref has no such
/// folder.
List<String> filesUnderTag(String ref, String folder) {
  final result = Process.runSync('git', [
    'ls-tree',
    '-r',
    '--name-only',
    ref,
    folder,
  ]);
  if (result.exitCode != 0) return const [];
  return [
    for (final line in (result.stdout as String).split('\n'))
      if (line.trim().isNotEmpty) line.trim(),
  ];
}
