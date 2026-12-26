import 'dart:async';

import 'package:cellar/src/cellar/lifecycle/bucket_ledger.dart';
import 'package:cellar/src/cellar/lifecycle/deletion_now.dart';
import 'package:cellar/src/cellar/lifecycle/lifecycle_failure.dart';
import 'package:cellar/src/foundation/callbacks.dart';
import 'package:cellar/src/foundation/clock.dart';

/// What time a deletion may believe: with a trusted source its answers, and
/// without one the device's clock, which a pass holds against what an earlier
/// look saved.
final class BelievedTime {
  /// Made once by the runner, after the parts it works with.
  BelievedTime({
    required this._trustedSource,
    required this._clock,
    required this._now,
    required this._stopped,
    required this.onLifecycleError,
  });
  final Future<DateTime?> Function()? _trustedSource;
  final Clock _clock;
  final DateTime Function() _now;
  final Completer<void> _stopped;

  /// Hears what a pass or a save could not do.
  final void Function(LifecycleFailure failure)? onLifecycleError;

  /// The latest answer [_trustedSource] gave in this run, with the readings of
  /// the device's two clocks when it came; null until the first answer.
  TrustedAnswer? heard;

  /// The age stamp a write of [bucket] gets, or null for none.
  ///
  /// With a trusted source a stamp is an upper bound of the write's time, or
  /// absent: the time of the source's latest answer this run plus the time since
  /// it came (A-1), the larger of what the monotonic clock and the wall clock
  /// say. It is null when the source has not answered in this run, and when the
  /// two differ by more than [stampClockTolerance]: the device slept or its clock
  /// was set, and no one knows how long ago the answer came. The next pass that
  /// hears an answer dates the object. Without one: the later of the device's clock
  /// and [bucket]'s believed time (B-2). Each stamp of a bucket is later than
  /// the one given before it in this run: a stamp in the same clock step as
  /// the last one is a microsecond later.
  DateTime? stampForWrite(BucketLedger bucket) {
    final candidate = _candidate(bucket);
    if (candidate == null) return null;
    final last = bucket.lastStamp;
    final next = last?.add(const Duration(microseconds: 1));
    final stamp = next != null && next.isAfter(candidate) ? next : candidate;
    bucket.lastStamp = stamp;
    return stamp;
  }

  DateTime? _candidate(BucketLedger bucket) {
    if (_trustedSource != null) {
      final heard = this.heard;
      if (heard == null) return null;
      final elapsed = _clock.monotonic() - heard.at;
      final wall = _now().difference(heard.wall); // clock-ok: withholds a stamp
      if ((wall - elapsed).abs() > stampClockTolerance) return null;
      return heard.time.toUtc().add(wall > elapsed ? wall : elapsed);
    }
    final now = _now().toUtc(); // clock-ok: stamps a date
    final believed = bucket.believed;
    return believed != null && believed.isAfter(now) ? believed : now;
  }

  /// The time a deletion of [bucket] may believe for this pass or sweep, or
  /// null when nothing may be deleted by age. With no trusted source it is
  /// the device clock; with one it is [deletionNow]'s answer and never the
  /// device's clock. It also says whether the source gave the time in this
  /// call. A source failure goes to [onLifecycleError] with no key.
  Future<BelievedNow> of(BucketLedger bucket) async {
    final source = _trustedSource;
    if (source == null) {
      final now = deletionNow(
        deviceNow: _now,
        clock: _clock,
        trustedNow: null,
        heard: null,
        saved: null,
        stop: _stopped.future,
        onAnswer: (_) {},
      );
      final (:time, :heard) = now as BelievedNow;
      return (time: time!.toUtc(), heard: heard);
    }
    final believed = await deletionNow(
      deviceNow: _now,
      clock: _clock,
      trustedNow: source,
      heard: heard,
      saved: bucket.witnessed ? bucket.lastPassAt : null,
      stop: _stopped.future,
      onAnswer: (answer) => heard = answer,
      onError: (error, stack) => tell(
        () => onLifecycleError?.call(
          LifecycleFailure(
            bucket: bucket.name,
            error: error,
            stackTrace: stack,
          ),
        ),
      ),
    );
    return (time: believed.time?.toUtc(), heard: believed.heard);
  }

  /// Whether a pass observes the clock for [bucket]: the first pass of this
  /// run, whatever started it, or a timer pass once a full `runInterval` has
  /// been measured in this process since the run's last observation. Every
  /// other pass reads the stamp and leaves it, so ten calls in a row are one
  /// observation.
  bool observes(BucketLedger bucket, {required bool fromTimer}) {
    if (!bucket.observedThisRun) return true;
    if (!fromTimer) return false;
    final interval = bucket.lifecycle?.runInterval;
    if (interval == null) return false;
    final since = bucket.stampedAt ?? Duration.zero;
    return _clock.monotonic() - since >= interval;
  }
}
