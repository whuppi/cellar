// Writes test/guards/interface_members.txt, the members of every interface an
// application implements, from the sources of lib. With `--check` it writes
// nothing, names each line that differs and exits 1 when one does. Run from the
// package root: make interface-members, or
// dart run tool/interface_members.dart [--check]
import 'dart:io';

import '../test/guards/interface_members.dart';

void main(List<String> arguments) {
  final check = arguments.length == 1 && arguments.single == '--check';
  if (arguments.isNotEmpty && !check) {
    stderr.writeln('usage: dart run tool/interface_members.dart [--check]');
    exit(64);
  }
  final file = File(interfaceMembersFile);
  final before = file.existsSync() ? file.readAsStringSync() : '';
  final after = renderInterfaceMembers();
  final old = before.split('\n').toSet();
  final now = after.split('\n').toSet();
  final changes = [
    for (final line in old.difference(now)) '- $line',
    for (final line in now.difference(old)) '+ $line',
  ];
  changes.forEach(stdout.writeln);
  if (before == after) {
    stdout.writeln('$interfaceMembersFile: as the sources say');
  } else if (check) {
    stderr.writeln(
      '$interfaceMembersFile differs from the sources of lib: '
      'docs/UPDATING.md, S3c, says when it may change',
    );
    exit(1);
  } else {
    file.writeAsStringSync(after);
    stdout.writeln('$interfaceMembersFile: written');
  }
}
