import 'dart:async';

import 'package:test/test.dart';

/// Runs [body] and fails if anything inside it, at any depth, made a timer.
Future<T> withoutTimers<T>(Future<T> Function() body) async {
  final made = <String>[];
  final result = await runZoned(
    body,
    zoneSpecification: ZoneSpecification(
      createTimer: (self, parent, zone, duration, callback) {
        made.add('Timer($duration)\n${StackTrace.current}');
        return parent.createTimer(zone, duration, callback);
      },
      createPeriodicTimer: (self, parent, zone, period, callback) {
        made.add('Timer.periodic($period)\n${StackTrace.current}');
        return parent.createPeriodicTimer(zone, period, callback);
      },
    ),
  );
  if (made.isNotEmpty) fail('a timer was made:\n${made.join('\n\n')}');
  return result;
}
