import 'dart:async';

import 'package:test/test.dart';

/// Runs [body] and fails if anything inside it, at any depth, made a timer.
///
/// A timer whose recorded stack holds [allowedFrom] is let through: the one
/// site a caller names, found by the stack the zone records. Every other timer
/// fails, whatever its stack.
Future<T> withoutTimers<T>(
  Future<T> Function() body, {
  String? allowedFrom,
}) async {
  final made = <String>[];
  void record(String what, StackTrace stack) {
    if (allowedFrom != null && '$stack'.contains(allowedFrom)) return;
    made.add('$what\n$stack');
  }

  final result = await runZoned(
    body,
    zoneSpecification: ZoneSpecification(
      createTimer: (self, parent, zone, duration, callback) {
        record('Timer($duration)', StackTrace.current);
        return parent.createTimer(zone, duration, callback);
      },
      createPeriodicTimer: (self, parent, zone, period, callback) {
        record('Timer.periodic($period)', StackTrace.current);
        return parent.createPeriodicTimer(zone, period, callback);
      },
    ),
  );
  if (made.isNotEmpty) fail('a timer was made:\n${made.join('\n\n')}');
  return result;
}

/// Runs [body] in a zone that adds every timer it makes to [timers], so a test
/// can tell whether a timer is still active once the body has ended.
Future<T> keepingTimers<T>(Future<T> Function() body, List<Timer> timers) =>
    runZoned(
      body,
      zoneSpecification: ZoneSpecification(
        createTimer: (self, parent, zone, duration, callback) {
          final timer = parent.createTimer(zone, duration, callback);
          timers.add(timer);
          return timer;
        },
        createPeriodicTimer: (self, parent, zone, period, callback) {
          final timer = parent.createPeriodicTimer(zone, period, callback);
          timers.add(timer);
          return timer;
        },
      ),
    );
