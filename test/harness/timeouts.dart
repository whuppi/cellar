import 'package:test/test.dart';

/// The bound of one test, in seconds on the reference machine. CI multiplies it
/// by the row's `SLOWDOWN`, the factor of its machine, so the same number holds on
/// every row.
///
/// Every test is bounded. `dart_test.yaml` gives a test with no bound of its
/// own [defaultSeconds]; a test that needs longer says `timeout: t(N)`, with
/// N about three times what the test took on the slowest machine it was
/// measured on, and at most [longestSeconds].
///
/// The bound is a factor, never `Timeout(Duration(...))`: the runner
/// multiplies factors by `--timeout` and leaves a duration as it is, so a
/// duration would not scale with the row's machine. `make test-guards`
/// refuses one.
Timeout t(int seconds) {
  if (seconds > longestSeconds) {
    throw ArgumentError.value(
      seconds,
      'seconds',
      'is more than longestSeconds ($longestSeconds); raise longestSeconds '
          'here, with the measurement that needs it',
    );
  }
  return Timeout.factor(seconds / defaultSeconds);
}

/// The longest bound a test may state, in seconds on the reference machine. The
/// row guard adds it, times the row's `SLOWDOWN`, to each test row's limit
/// (`inner_limit_seconds` in tool/support.yaml); `make test-guards` checks the
/// two agree.
const int longestSeconds = 60;

/// What a test with no bound of its own gets, in seconds on the reference
/// machine: the `timeout` line of `dart_test.yaml` is one number with this one,
/// which `make test-guards` checks.
const int defaultSeconds = 5;
