/// A seeded generator of our own. It is Park-Miller on 31 bits: every product
/// stays under 2^53, so the VM and the browser compilers, whose integers are
/// not 64-bit, return the same sequence for the same seed.
library;

/// The seeded generator of a run. The same seed gives the same sequence on
/// every compiler.
final class Rng {
  /// A generator started from [seed]. A seed that is a multiple of the modulus
  /// starts from 1, since 0 is a fixed point.
  Rng(int seed) : _state = seed % _modulus == 0 ? 1 : seed % _modulus;

  static const int _modulus = 2147483647;
  static const int _multiplier = 48271;

  int _state;

  /// The next value, in 1 to 2^31 - 2.
  int next() {
    _state = (_state * _multiplier) % _modulus;
    return _state;
  }

  /// A value in 0 to [n] - 1; [n] is above 0.
  int below(int n) => next() % n;

  /// True in [percent] of calls, for 0 to 100.
  bool chance(int percent) => below(100) < percent;

  /// One of [items], by the next value.
  T pick<T>(List<T> items) => items[below(items.length)];
}
