// Writes the generated blocks of tool/needs.yaml: the four choosers of README.md
// and the list of promised rows in docs/CAPABILITY_ROADMAP.md. Run from the
// package root:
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
  for (final block in generatedBlocks) {
    final file = File(fileOfBlock(block));
    final text = file.readAsStringSync();
    final begin = needsBegin(block);
    final end = needsEnd(block);
    final start = text.indexOf(begin);
    final stop = text.indexOf(end);
    if (start < 0 || stop < start) {
      stderr.writeln('${file.path} needs $begin ... $end around its block');
      exit(1);
    }
    final head = text.substring(0, start + begin.length);
    final tail = text.substring(stop);
    file.writeAsStringSync('$head\n${renderBlock(data, block)}\n$tail');
    stdout.writeln('${file.path}: needs block written: $block');
  }
}
