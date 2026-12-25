/// The clock of lib/src. Every wall-clock read and every elapsed-time read in
/// lib/src goes through this file: `test/guards/clock_guard_test.dart` refuses
/// `DateTime.now` and `Stopwatch` anywhere else but in lib/src/testing, so a
/// test that fixes a [Clock] fixes every read it reaches.
library;

/// The two readings of time a backend makes.
abstract interface class Clock {
  /// The wall-clock time.
  DateTime now();

  /// The time elapsed since the clock started. It never goes back.
  Duration monotonic();
}

/// The real clocks of the device.
final class SystemClock implements Clock {
  /// The clocks of the device, which start at their first read.
  const SystemClock();

  static final Stopwatch _elapsed = Stopwatch()..start();

  @override
  DateTime now() => DateTime.now();

  @override
  Duration monotonic() => _elapsed.elapsed;
}

/// The clock a backend reads when it is given none.
const Clock systemClock = SystemClock();
