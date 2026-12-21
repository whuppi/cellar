import 'dart:async';

/// A clock this test does not own (a file's date, the browser's) must read
/// later than now. Longer is always right.
Future<void> clockMovesOn(Duration atLeast, {required String so}) =>
    Future<void>.delayed(atLeast);

/// Something this test cannot join (the OS, another process, a browser
/// feature) must have had time to act, and [stays] must still hold. Longer is
/// always right; shorter only makes the check weaker.
Future<void> givenTime(Duration window, {required String stays}) =>
    Future<void>.delayed(window);

/// Samples beside real work (a heap, the isolate's liveness).
Timer sampleEvery(Duration period, void Function() sample) =>
    Timer.periodic(period, (_) => sample());
