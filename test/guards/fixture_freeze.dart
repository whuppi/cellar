/// When a committed fixture is frozen: from the moment its tag exists. Before it,
/// the stores of a new format can be written again, since a fix under `lib/` after
/// they reached `dev` makes them the stores of other code.
library;

import 'dart:io';

import 'pack_manifest.dart';

/// Whether a release tag exists.
enum TagState {
  /// It does: its fixtures are frozen.
  exists,

  /// Origin answered that it has no such tag, and nothing here says otherwise.
  absent,

  /// Origin could not be asked: the fixtures count as frozen.
  unknown,
}

/// Whether [tag] exists, asked in the clone [clone] (this one by default).
///
/// The answer "no" comes from origin alone. The tag is made there, so a clone
/// that never fetched it, or that deleted its own copy, changes nothing. A tag
/// that is seen here, or one of [released], the versions the changelogs call
/// released, exists without asking: origin may be a fork that lacks it. Without
/// an answer nothing is allowed, so a run that is offline can only be stricter.
TagState tagStateOf(
  String tag, {
  Set<String> released = const {},
  String? clone,
}) {
  ProcessResult git(List<String> args) => Process.runSync(
    'git',
    args,
    workingDirectory: clone,
    // Asks nobody for a password: a guard that waits is a guard that hangs.
    environment: const {
      'GIT_TERMINAL_PROMPT': '0',
      'GIT_SSH_COMMAND': 'ssh -o BatchMode=yes -o ConnectTimeout=10',
    },
  );
  final here = git(['rev-parse', '--verify', '--quiet', 'refs/tags/$tag']);
  if (here.exitCode == 0 || released.contains(tag)) return TagState.exists;
  final there = git(['ls-remote', '--tags', 'origin', 'refs/tags/$tag']);
  if (there.exitCode != 0) return TagState.unknown;
  return (there.stdout as String).trim().isEmpty
      ? TagState.absent
      : TagState.exists;
}

/// The problems of the fixtures under [root] that are [deleted] or [changed]
/// since the merge base, each a path `[root]/<tag>/…`.
///
/// Nothing is ever deleted. A manifest may gain rows, whether its tag exists or
/// not: [manifestGrowth] says why the change of the one it is asked about is more
/// than that, or null. Any other change is allowed only in the folder of a tag
/// that [tagStateOf] finds absent, and only when the manifest there names the
/// `lib/` of HEAD ([treeInManifest], [headTree]): the stores were written again,
/// not edited. Each folder is judged by its own tag.
List<String> appendOnlyProblems({
  required String root,
  required List<String> deleted,
  required List<String> changed,
  required TagState Function(String tag) tagStateOf,
  required String? Function(String path) manifestGrowth,
  required String? Function(String tag) treeInManifest,
  required String headTree,
}) {
  final byTag = <String, List<String>>{};
  final more = <String, String>{};
  for (final path in changed) {
    if (path.endsWith('/$manifestName')) {
      final problem = manifestGrowth(path);
      if (problem == null) continue;
      more[path] = ' ($problem)';
    }
    final tag = path.substring(root.length + 1).split('/').first;
    byTag.putIfAbsent(tag, () => []).add(path);
  }

  /// Why the changed files of [tag] are refused, or null.
  String? refusal(String tag) {
    switch (tagStateOf(tag)) {
      case TagState.exists:
        return '$tag exists';
      case TagState.unknown:
        return 'origin did not say whether $tag exists: run this guard where '
            'origin can be reached';
      case TagState.absent:
        final wrote = treeInManifest(tag);
        if (wrote == headTree) return null;
        return 'the manifest of $tag names the lib/ of tree $wrote, not of HEAD '
            '($headTree): remove its folder and write its stores again '
            '(make compat-sealed-fixtures TAG=$tag)';
    }
  }

  return [
    for (final path in deleted) '$path is deleted',
    for (final MapEntry(key: tag, value: paths) in byTag.entries)
      if (refusal(tag) case final why?)
        for (final path in paths) '$path changed${more[path] ?? ''}, and $why',
  ];
}
