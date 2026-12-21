// Writes the "Which call do I use" table in README.md from tool/needs.yaml.
// Run from the package root: dart run tool/needs.dart
import 'dart:io';

import '../test/guards/needs_render.dart';

void main() {
  final data = loadNeeds();
  final table = renderCallTable(data);
  final readme = File('README.md');
  final text = readme.readAsStringSync();
  final begin = text.indexOf(needsBegin);
  final end = text.indexOf(needsEnd);
  if (begin < 0 || end < 0 || end < begin) {
    stderr.writeln(
      'README.md needs $needsBegin ... $needsEnd around the table',
    );
    exit(1);
  }
  final head = text.substring(0, begin + needsBegin.length);
  final tail = text.substring(end);
  final updated = '$head\n$table\n$tail';
  readme.writeAsStringSync(updated);
  stdout.writeln('README.md: Which call do I use table written');
}
