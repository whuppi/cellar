// Names the tests that started in a run and never finished, from the json
// reporter files the test targets write. `make test-hung` runs it once a row
// is ended at its limit, and `make test-web` once its run fails. It exits 0
// always: it names, it does not judge.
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

/// The tests a run left behind: ended as `error` with no error said. That is how
/// `package:test` ends the running test when a run is stopped from outside, and
/// that test and every one after it once the browser is gone. Its GitHub reporter shows them as passed, and only the exit
/// code says that the run failed. The first of them is where the run was cut off.
List<String> cutOffTests(String text) {
  final names = <int, String>{};
  final said = <int>{};
  final left = <String>[];
  for (final line in const LineSplitter().convert(text)) {
    final Object? event;
    try {
      event = jsonDecode(line);
    } on FormatException {
      continue;
    }
    if (event is! Map<String, Object?>) continue;
    switch (event['type']) {
      case 'testStart':
        final test = event['test']! as Map<String, Object?>;
        names[test['id']! as int] = test['name']! as String;
      case 'error':
        said.add(event['testID']! as int);
      case 'testDone':
        final id = event['testID']! as int;
        if (event['result'] == 'error' && !said.contains(id)) {
          left.add(names[id] ?? 'test $id');
        }
    }
  }
  return left;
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
    final left = cutOffTests(text);
    if (left.isNotEmpty) {
      stdout.writeln(
        '::error::test-hung: ${file.path}: the run was cut off in '
        '"${left.first}": its browser went away, or its time ran out',
      );
    }
    if (result.unreadable > 0) {
      stdout.writeln(
        '::notice::test-hung: ${file.path}: ${result.unreadable} line(s) '
        'unreadable',
      );
    }
  }
}
