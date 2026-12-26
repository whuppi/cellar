/// The time a deletion may believe.
///
/// Every deleting age rule reads this and no other clock: `maxAge` and the
/// retention of a volume copy in flight. Without a trusted source it is the
/// device clock's reading, which the age rule (P1-P5) has an earlier look
/// save. With one, the trusted-time rules decide:
///
/// 1. The source answers T: the deletion believes T, and the caller keeps T
///    with the monotonic reading when it came.
/// 2. The source answers null, throws, or has not answered within
///    [trustedNowWait]: an earlier answer this run plus the monotonic time since
///    it came; else the witnessed time saved in the record; else nothing, and
///    nothing is deleted by age. A late answer or error is ignored.
/// 3. While a source is given, the device's clock never makes an object older:
///    it can only withhold the stamp of a write, or make it later by at most
///    [stampClockTolerance].
/// 4. An error from the source is reported and not rethrown: a deletion never
///    fails because its source failed.
/// 5. Only an answer heard by this call may be written onto an object as its
///    age stamp (`heard` of [BelievedNow]). The time of rule 2 is one from before,
///    so it is earlier than the write of an object that came since: it may keep
///    an object, and must not date one.
library;

import 'dart:async';

import 'package:cellar/src/foundation/clock.dart';

/// How long one pass waits for the trusted source to answer before it goes on
/// without it: a few seconds. A late answer or error is ignored.
const Duration trustedNowWait = Duration(seconds: 3);

/// The application's trusted source: the current time from a source the
/// application trusts more than the device's clock, or null when it has none
/// right now.
typedef TrustedNow = Future<DateTime?> Function();

/// How far the device's two clocks may differ about the time since the last
/// answer before a write gets no stamp: more than the system's usual corrections
/// of its clock, and far less than any `maxAge`.
const Duration stampClockTolerance = Duration(seconds: 5);

/// A trusted answer heard in this run: the time it gave, and the monotonic
/// reading and the wall clock's when it came.
typedef TrustedAnswer = ({DateTime time, Duration at, DateTime wall});

/// What a deletion believes: a `time`, or null for nothing, and whether it is an
/// answer this call `heard` itself, not one from before (rule 5). A reading of
/// the device's clock, with no source, counts as heard.
typedef BelievedNow = ({DateTime? time, bool heard});

/// The time a deletion may believe for one pass or sweep.
///
/// [trustedNow] is the source the application gave, or null when it gave
/// none; with none it answers [deviceNow] directly (no Future), so a pass
/// without a source takes no await there and nothing else is read.
///
/// [heard] is the latest answer [trustedNow] gave in this run, with the
/// monotonic reading when it came, or null when it has given none yet;
/// [saved] is the witnessed time the bucket's record holds, or null when it
/// holds none. [onAnswer] is called when this call hears a new answer, so the
/// caller keeps it in the run.
///
/// [stop] completes when the deletion must not wait longer for an answer
/// (a dispose): the wait ends and the rules above decide with what was heard
/// before. [wait] is the longest wait for a new answer (default
/// [trustedNowWait]): past it the same rules decide and a late answer or
/// error is ignored. A failure is reported to [onError] once when this call is
/// the one that heard it, and never to an error handler after [stop].
FutureOr<BelievedNow> deletionNow({
  required DateTime Function() deviceNow,
  required Clock clock,
  required TrustedNow? trustedNow,
  required TrustedAnswer? heard,
  required DateTime? saved,
  required Future<void> stop,
  required void Function(TrustedAnswer answer) onAnswer,
  void Function(Object error, StackTrace stack)? onError,
  Duration wait = trustedNowWait,
}) {
  if (trustedNow == null) return (time: deviceNow(), heard: true);
  return _trustedDeletionNow(
    deviceNow: deviceNow,
    clock: clock,
    trustedNow: trustedNow,
    heard: heard,
    saved: saved,
    stop: stop,
    onAnswer: onAnswer,
    onError: onError,
    wait: wait,
  );
}

Future<BelievedNow> _trustedDeletionNow({
  required DateTime Function() deviceNow,
  required Clock clock,
  required TrustedNow trustedNow,
  required TrustedAnswer? heard,
  required DateTime? saved,
  required Future<void> stop,
  required void Function(TrustedAnswer answer) onAnswer,
  void Function(Object error, StackTrace stack)? onError,
  required Duration wait,
}) async {
  (Object, StackTrace)? failure;
  var stopped = false;
  var timedOut = false;
  var settled = false;
  Future<DateTime?> ask() async {
    try {
      final time = await trustedNow();
      return settled || time == null ? null : time;
    } catch (error, stack) {
      if (!settled && !stopped) failure = (error, stack);
      return null;
    }
  }

  final bounded = Completer<void>();
  final timer = Timer(wait, () {
    timedOut = true;
    if (!bounded.isCompleted) bounded.complete();
  });
  try {
    final answer = await Future.any<DateTime?>([
      ask(),
      stop.then((_) {
        stopped = true;
        return null;
      }),
      bounded.future.then((_) => null),
    ]);
    settled = true;
    if (!stopped && !timedOut) {
      if (failure case (final error, final stack)) {
        onError?.call(error, stack);
      } else if (answer != null) {
        onAnswer((time: answer, at: clock.monotonic(), wall: deviceNow()));
        return (time: answer, heard: true);
      }
    }
  } finally {
    settled = true;
    timer.cancel();
  }
  final earlier = heard;
  if (earlier != null) {
    final passed = clock.monotonic() - earlier.at;
    return (time: earlier.time.add(passed), heard: false);
  }
  return (time: saved, heard: false);
}
