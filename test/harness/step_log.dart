import 'dart:async';

import 'package:test/test.dart';

/// The steps of the running test, as they start and end. A test that fails for
/// any reason prints its last steps in a tear-down, and names the one that was
/// running: the tear-down runs after a timeout too, since package:test waits
/// for the body and then runs the tear-downs.
///
/// A bounded step is awaited with [boundedStep]; a wait that is not a future
/// (a poll) is bracketed by [noteStepStart] and [noteStepEnd].
extension BoundedStep<T> on Future<T> {
  /// Awaits this future for at most [bound]. A step that does not finish in time
  /// fails the test, naming [where]; the step log of the test is printed when
  /// it fails.
  Future<T> boundedStep(Duration bound, String where) {
    final log = _logOfRunningTest();
    log.lines.add('start $where');
    return timeout(
      bound,
      onTimeout: () => fail('step did not finish within $bound: $where'),
    ).then((value) {
      log.lines.add('end $where');
      return value;
    });
  }
}

/// Records that the step [where] has started, for a wait that is not a future.
void noteStepStart(String where) =>
    _logOfRunningTest().lines.add('start $where');

/// Records that the step [where] has ended, after [noteStepStart].
void noteStepEnd(String where) => _logOfRunningTest().lines.add('end $where');

final class _StepLog {
  final List<String> lines = [];
  bool closed = false;
}

_StepLog? _current;

_StepLog _logOfRunningTest() {
  final current = _current;
  if (current != null && !current.closed) return current;
  final log = _StepLog();
  _current = log;
  addTearDown(() {
    log.closed = true;
    printOnFailure(_report(log));
  });
  return log;
}

/// The last steps of [log], and the step that was running when the test ended.
String _report(_StepLog log) {
  const shown = 40;
  final lines = log.lines;
  final started = <String>[];
  for (final line in lines) {
    if (line.startsWith('start ')) {
      started.add(line.substring('start '.length));
    } else if (line.startsWith('end ')) {
      started.remove(line.substring('end '.length));
    }
  }
  final tail = lines.length > shown
      ? lines.sublist(lines.length - shown)
      : lines;
  final running = started.isEmpty ? 'none' : started.last;
  return 'step log (last ${tail.length} of ${lines.length} entries):\n'
      '${tail.join('\n')}\n'
      'running at the end: $running';
}
