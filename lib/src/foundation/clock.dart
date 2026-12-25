/// The clock of lib/src. Every wall-clock read and every elapsed-time read in
/// lib/src goes through this file: `test/guards/clock_guard_test.dart` refuses
/// `DateTime.now` and `Stopwatch` anywhere else but in lib/src/testing, so a
/// test that fixes a [Clock] fixes every read it reaches.
library;

import 'package:cellar/src/foundation/monotonic/monotonic_io.dart'
    if (dart.library.js_interop) 'package:cellar/src/foundation/monotonic/monotonic_web.dart';

/// The two readings of time a backend makes.
abstract interface class Clock {
  /// The wall-clock time.
  DateTime now();

  /// The time elapsed since the clock started. It never goes back, and on some
  /// systems it stands still while the device sleeps.
  Duration monotonic();
}

/// The real clocks of the device.
final class SystemClock implements Clock {
  /// The clocks of the device, which start at their first read.
  const SystemClock();

  @override
  DateTime now() => DateTime.now();

  @override
  Duration monotonic() => monotonicNow();
}

/// The clock a backend reads when it is given none.
const Clock systemClock = SystemClock();
