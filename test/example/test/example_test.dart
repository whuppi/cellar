// vm-only: the showcase writes to a real directory through Cellar.withBackends.
//
// Runs the pub.dev showcase (example/main.dart) and pins its output, so every
// claim on the Example tab stays proven. The pinned lines are in
// expected_output.txt, which `make verify-example` holds the built program to
// as well. When the showcase gains a section, pin its lines there in the same
// commit.
@TestOn('vm')
library;

import 'dart:io';

import 'package:test/test.dart';

import '../../../example/main.dart';

/// The label of a `label: value` line.
String _labelOf(String line) => line.substring(0, line.indexOf(': '));

void main() {
  final expected = File('expected_output.txt').readAsLinesSync();
  late List<String> output;

  setUpAll(() async => output = await runShowcase());

  test('showcase prints the pinned labels, in their order, each once', () {
    final labels = [for (final line in output) _labelOf(line)];
    expect(labels, [for (final line in expected) _labelOf(line)]);
    expect(
      labels.toSet(),
      hasLength(output.length),
      reason: 'duplicate showcase labels would hide a pinned line',
    );
  });

  for (final (section, says) in const [
    ('store', 'write, head, copy, list, deletePrefix'),
    ('stream', 'range reads and constant-memory streaming'),
    ('buckets', 'lifecycle eviction and clearBucket'),
    ('scope', 'keys are scope-relative, stored under the prefix'),
    ('watch', 'a write and a prefix delete are announced'),
    (
      'encrypt',
      'a sealed object, one chunk of a large one, and a download that plays '
          'before it ends',
    ),
    ('materialize', 'a real file for non-Dart code'),
    ('volume', 'made, listed, sized and deleted by cellar, never an object'),
    ('backend', 'a hand-built chunked stack under a key prefix'),
    ('errors', 'typed errors'),
  ]) {
    test('$section — $says', () {
      List<String> ofSection(List<String> lines) => [
        for (final line in lines)
          if (line.startsWith('$section.')) line,
      ];
      expect(ofSection(expected), isNotEmpty);
      expect(ofSection(output), ofSection(expected));
    });
  }
}
