// Prints the web runs of a release tag, one `<stack>/<seed>` a line, from the table
// in core/fixture_stacks.dart. run_compat_web.sh reads the list to skip the runs
// whose files are there.
//
// usage: dart tool/compat/web/web_runs.dart <tag>
import 'dart:io';

import '../core/fixture_stacks.dart';

void main(List<String> args) {
  if (args.length != 1) {
    stderr.writeln('usage: dart tool/compat/web/web_runs.dart <tag>');
    exit(2);
  }
  final tag = args.single;
  final stacks = compatWebTagStacks[tag];
  if (stacks == null) {
    stderr.writeln('$tag is not a tag of tool/compat/core/fixture_stacks.dart');
    exit(2);
  }
  for (final stack in stacks) {
    for (final seed in seedsOf(tag, stack)) {
      stdout.writeln('$stack/$seed');
    }
  }
}
