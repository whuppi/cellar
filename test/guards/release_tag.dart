// Reads the v* release tags and the files at them, for the guards that compare a
// committed file with the release that shipped it. The CI row fetches full
// history and tags (fetch-depth: 0 in .github/row-steps.yml).
library;

import 'dart:io';

final List<String> _tags = () {
  final result = Process.runSync('git', ['tag', '--list', 'v*']);
  if (result.exitCode != 0) {
    throw StateError('git tag failed: ${result.stderr}');
  }
  final names = [
    for (final line in (result.stdout as String).split('\n'))
      if (line.trim().isNotEmpty) line.trim(),
  ];
  return names..sort(compareReleases);
}();

/// Every v* tag, newest first by semantic-version order.
List<String> releaseTags() => List.unmodifiable(_tags.reversed);

/// Orders two release tags `v<major>.<minor>.<patch>[-<prerelease>]` by semantic
/// version: a prerelease sorts below its release, and a prerelease's dot-separated
/// identifiers compare as numbers when both are numbers, else as text.
int compareReleases(String a, String b) {
  final left = _parseRelease(a);
  final right = _parseRelease(b);
  for (var i = 0; i < 3; i++) {
    final order = left.core[i].compareTo(right.core[i]);
    if (order != 0) return order;
  }
  final (leftPre, rightPre) = (left.pre, right.pre);
  if (leftPre == null || rightPre == null) {
    if (leftPre == rightPre) return 0;
    return leftPre == null ? 1 : -1;
  }
  final leftIds = leftPre.split('.');
  final rightIds = rightPre.split('.');
  for (var i = 0; i < leftIds.length && i < rightIds.length; i++) {
    final order = _compareIdentifier(leftIds[i], rightIds[i]);
    if (order != 0) return order;
  }
  return leftIds.length.compareTo(rightIds.length);
}

({List<int> core, String? pre}) _parseRelease(String tag) {
  final body = tag.substring(1);
  final dash = body.indexOf('-');
  final coreText = dash < 0 ? body : body.substring(0, dash);
  final parts = coreText.split('.');
  if (parts.length != 3 || parts.any((p) => int.tryParse(p) == null)) {
    throw FormatException('$tag is not a release tag v<major>.<minor>.<patch>');
  }
  return (
    core: [for (final p in parts) int.parse(p)],
    pre: dash < 0 ? null : body.substring(dash + 1),
  );
}

int _compareIdentifier(String a, String b) {
  final x = int.tryParse(a);
  final y = int.tryParse(b);
  if (x != null && y != null) return x.compareTo(y);
  if (x != null) return -1;
  if (y != null) return 1;
  return a.compareTo(b);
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
