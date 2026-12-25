// Writes the generated blocks of README.md from tool/needs.yaml: the four
// choosers and the list of promised rows. Run from the package root:
// dart run tool/needs.dart
import 'dart:io';

import '../test/guards/needs_render.dart';

void main() {
  final data = loadNeeds();
  final problems = needsProblems(data);
  if (problems.isNotEmpty) {
    stderr.writeln(problems.join('\n'));
    exit(1);
  }
  final readme = File('README.md');
  var text = readme.readAsStringSync();
  for (final block in generatedBlocks) {
    final begin = needsBegin(block);
    final end = needsEnd(block);
    final start = text.indexOf(begin);
    final stop = text.indexOf(end);
    if (start < 0 || stop < start) {
      stderr.writeln('README.md needs $begin ... $end around its block');
      exit(1);
    }
    final head = text.substring(0, start + begin.length);
    final tail = text.substring(stop);
    text = '$head\n${renderBlock(data, block)}\n$tail';
  }
  readme.writeAsStringSync(text);
  stdout.writeln(
    'README.md: needs blocks written: ${generatedBlocks.join(', ')}',
  );
}
