// Compares the fixture lock with the last release that shipped it.
//
// Wall 7 reads test/fixtures/stores/lock.sha256 at the newest v* tag, or, before
// the first 2.0 tag exists, at the merge base with origin/dev (computed, never
// a pinned commit). The CI row fetches full history, tags and branches
// (fetch-depth: 0 in .github/row-steps.yml).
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

/// The ref the fixture lock is compared with: the newest v* tag once a 2.0
/// tag exists, otherwise the merge base with origin/dev.
String? fixtureLockBaseline() {
  if (_tags.any((tag) => tag.startsWith('v2.') || tag == 'v2')) {
    return _tags.first;
  }
  for (final branch in const ['origin/dev', 'dev']) {
    final result = Process.runSync('git', ['merge-base', 'HEAD', branch]);
    if (result.exitCode == 0) {
      final base = (result.stdout as String).trim();
      if (base.isNotEmpty) return base;
    }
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
