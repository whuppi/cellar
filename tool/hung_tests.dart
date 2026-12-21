// Names the tests that started in a run and never finished, from the json
// reporter files the test targets write. `make test-hung` runs it once a row
// is ended at its limit. It exits 0 always: it names, it does not judge.
import 'dart:convert';
import 'dart:io';

/// The names of the tests in one reporter file that started and never
/// finished, and how many of its lines did not parse (a run killed mid-line).
({List<String> unfinished, int unreadable}) unfinishedTests(String text) {
  final started = <int, String>{};
  final finished = <int>{};
  var unreadable = 0;
  for (final line in const LineSplitter().convert(text)) {
    if (line.trim().isEmpty) continue;
    final Object? event;
    try {
      event = jsonDecode(line);
    } on FormatException {
      unreadable++;
      continue;
    }
    if (event is! Map<String, Object?>) {
      unreadable++;
      continue;
    }
    switch (event['type']) {
      case 'testStart':
        final test = event['test'];
        if (test is Map<String, Object?>) {
          started[test['id'] as int] = test['name'] as String;
        }
      case 'testDone':
        finished.add(event['testID'] as int);
    }
  }
  return (
    unfinished: [
      for (final entry in started.entries)
        if (!finished.contains(entry.key)) entry.value,
    ],
    unreadable: unreadable,
  );
}

void main(List<String> args) {
  final dir = Directory(args.isEmpty ? 'test-results' : args.first);
  final files = dir.existsSync()
      ? (dir
            .listSync()
            .whereType<File>()
            .where((f) => f.path.endsWith('.json'))
            .toList()
          ..sort((a, b) => a.path.compareTo(b.path)))
      : <File>[];
  if (files.isEmpty) {
    stdout.writeln('test-hung: no json reporter files in ${dir.path}');
  }
  for (final file in files) {
    final String text;
    try {
      text = file.readAsStringSync();
    } on FileSystemException catch (error) {
      stdout.writeln('::notice::test-hung: ${file.path} unreadable: $error');
      continue;
    }
    final result = unfinishedTests(text);
    for (final name in result.unfinished) {
      stdout.writeln('::error::test-hung: ${file.path}: never finished: $name');
    }
    if (result.unreadable > 0) {
      stdout.writeln(
        '::notice::test-hung: ${file.path}: ${result.unreadable} line(s) '
        'unreadable',
      );
    }
  }
}
