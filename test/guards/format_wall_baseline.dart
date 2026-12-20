// The append-only baseline for the format locks until 2.0.0 is tagged.
//
// Wall 7 compares test/fixtures/stores/lock.sha256 and tool/frozen.lock with
// this commit: every line they held here is still present and equal. It is
// the branch point after the fixture rename (commit 2a854f5), where the
// fixture lock first had its format_N/at_release paths and tool/frozen.lock
// had not yet been written. Once 2.0.0 is tagged, this constant becomes the
// previous release tag instead.
library;

import 'dart:io';

/// The commit the locks and the record corpus are compared against until
/// 2.0.0 is tagged.
const String formatWallBaseline = '2a854f5738db676fa3a2886b265d6657fe4c64f9';

/// Ensures [formatWallBaseline] is present in this clone: CI checks out one
/// commit, so a shallow clone fetches just this commit when the guards ask.
void ensureFormatBaseline() {
  final present = Process.runSync('git', [
    'cat-file',
    '-e',
    '$formatWallBaseline^{commit}',
  ]);
  if (present.exitCode == 0) return;
  final fetched = Process.runSync('git', [
    'fetch',
    '--depth=1',
    'origin',
    formatWallBaseline,
  ]);
  if (fetched.exitCode != 0) {
    throw StateError(
      'cannot fetch baseline $formatWallBaseline: ${fetched.stderr}',
    );
  }
}

/// Reads [path] at [formatWallBaseline], or null when the file was not there.
String? baselineFile(String path) {
  ensureFormatBaseline();
  final result = Process.runSync('git', ['show', '$formatWallBaseline:$path']);
  if (result.exitCode != 0) return null;
  return result.stdout as String;
}
