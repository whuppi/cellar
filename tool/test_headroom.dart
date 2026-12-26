// Names every test that uses more than half of its bound when its file runs
// alone (docs/UPDATING.md, "The bound of a test"). `make test-headroom` runs it.
//
// Every bound is a factor of `--timeout` (test/harness/timeouts.dart), so half
// that factor ends exactly the tests that need more than half of theirs. One
// runner file runs at a time, with nothing beside it.
//
// usage: dart run tool/test_headroom.dart [<runner file>...]
//
// A busy machine makes a test slower and never faster: a run that names nothing
// holds whatever the load, and a test it names is judged again on a quiet
// machine. So each file's line gives the load. It exits 0 when it names nothing,
// 1 when it names a test, and 2 when a file could not be judged.
import 'dart:convert';
import 'dart:io';

/// What one run's json report says of its tests: how many ran and in how many
/// seconds, which went over
/// half of their bound, with the words of the runner's timeout, and which failed
/// for another reason. The field `ended` is false for a report cut off before its end.
({int ran, int seconds, List<String> over, List<String> failed, bool ended})
headroomOf(Iterable<String> report) {
  final names = <int, String>{};
  final over = <int, String>{};
  final failed = <int>{};
  final hidden = <int>{};
  var ended = false;
  var seconds = 0;
  for (final line in report) {
    if (!line.startsWith('{')) continue;
    final event = jsonDecode(line) as Map<String, Object?>;
    if (event['time'] case final int time) seconds = time ~/ 1000;
    switch (event['type']) {
      case 'testStart':
        final test = event['test']! as Map<String, Object?>;
        names[test['id']! as int] = test['name']! as String;
      case 'error':
        final id = event['testID']! as int;
        final half = RegExp(r'Test timed out after ([\d.]+ \w+)')
            .firstMatch('${event['error']}')
            ?.group(1);
        if (half != null) {
          over[id] = half;
        } else {
          failed.add(id);
        }
      case 'testDone':
        if (event['hidden'] == true) hidden.add(event['testID']! as int);
      case 'done':
        ended = event['success'] != null;
    }
  }
  // What a test that was ended did afterwards is no second finding.
  failed.removeWhere(over.containsKey);
  return (
    ran: names.length - hidden.length,
    seconds: seconds,
    over: [
      for (final MapEntry(:key, :value) in over.entries)
        '${names[key]}: more than $value',
    ],
    failed: [for (final id in failed) names[id] ?? 'test $id'],
    ended: ended,
  );
}

/// The machine's load over the last minute, as `uptime` says it, or a dash
/// where there is no `uptime`.
String _load() {
  if (Platform.isWindows) return '-';
  final said = Process.runSync('uptime', const []).stdout as String;
  return RegExp(r'load averages?: ([\d.]+)').firstMatch(said)?.group(1) ?? '-';
}

Future<void> main(List<String> args) async {
  final slowdown = int.parse(Platform.environment['SLOWDOWN'] ?? '1');
  final files =
      args.isNotEmpty
            ? args
            : [
                for (final entity in Directory('test/runners').listSync())
                  if (entity is File && entity.path.endsWith('_test.dart'))
                    entity.path.replaceAll(r'\', '/'),
              ]
        ..sort();
  var named = 0;
  var unjudged = 0;
  for (final file in files) {
    // The other browser runners need a build or a variant of their own, and
    // run the same batteries.
    final browser = File(file)
        .readAsStringSync()
        .contains("@TestOn('browser')");
    if (browser && args.isEmpty && !file.endsWith('/web_runner_test.dart')) {
      continue;
    }
    final before = _load();
    final process = await Process.start(Platform.resolvedExecutable, [
      'test',
      file,
      '--platform=${browser ? 'chrome' : 'vm'}',
      '--timeout=${slowdown / 2}x',
      '--exclude-tags=cross-version',
      '--concurrency=1',
      '--reporter=json',
    ]);
    final errors = process.stderr.transform(utf8.decoder).join();
    final report = await process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .toList();
    await process.exitCode;
    final (:ran, :seconds, :over, :failed, :ended) = headroomOf(report);
    stdout.writeln(
      '$file: $ran tests in $seconds s, '
      'load $before to ${_load()} on ${Platform.numberOfProcessors} cores, '
      '${over.length} over half of their bound',
    );
    for (final test in over) {
      stdout.writeln('  over half: $test');
    }
    for (final test in failed) {
      stdout.writeln('  failed, which says nothing about its time: $test');
    }
    if (ran == 0 || !ended) stdout.writeln('  not judged:\n${await errors}');
    named += over.length;
    if (failed.isNotEmpty || ran == 0 || !ended) unjudged++;
  }
  exitCode = unjudged > 0
      ? 2
      : named > 0
      ? 1
      : 0;
}
