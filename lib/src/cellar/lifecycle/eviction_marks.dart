import 'dart:typed_data';

import 'package:cellar/src/foundation/key_hash.dart';

/// The marks of a bucket with `EvictionOrder.unreadFirst`: two bit sets of the
/// same size, `current` and `previous`, indexed by the hash of a key.
///
/// A read sets one bit of `current`. An object is marked when its bit is set in
/// either set, and no mark is ever cleared for one key: a turn drops
/// `previous` whole and makes `current` the new `previous`.
class EvictionMarks {
  /// Marks of [bits] bits each, all clear. [bits] is a power of two between
  /// [minBits] and [maxBits].
  EvictionMarks({this.bits = minBits})
    : assert(isValidBits(bits)),
      _current = Uint8List(bits >> 3),
      _previous = Uint8List(bits >> 3);

  /// The fewest bits a set has.
  static const int minBits = 1024;

  /// The most bits a set has: 128 KiB of memory for each of the two.
  static const int maxBits = 1 << 20;

  /// Whether [bits] is a size a set may have.
  static bool isValidBits(int bits) =>
      bits >= minBits && bits <= maxBits && (bits & (bits - 1)) == 0;

  /// The number of bits in each set.
  int bits;

  Uint8List _current;
  Uint8List _previous;

  /// The stored bytes evicted for size since the last turn.
  int turnBytes = 0;

  /// The size for a bucket whose last walk met [objects] objects: the smallest
  /// power of two that is at least eight times that, within the limits.
  static int bitsFor(int objects) {
    var size = minBits;
    while (size < maxBits && size < objects * 8) {
      size <<= 1;
    }
    return size;
  }

  /// The set of bits as bytes, for the saved record.
  Uint8List get currentBytes => _current;

  /// The set of bits of the turn before, as bytes.
  Uint8List get previousBytes => _previous;

  /// Replaces both sets with [current] and [previous], each [bits] bits.
  void load(int bits, Uint8List current, Uint8List previous) {
    this.bits = bits;
    _current = Uint8List.fromList(current);
    _previous = Uint8List.fromList(previous);
  }

  int _index(String key) => keyHash(key) & (bits - 1);

  /// Marks [key]. True when its bit was not set in `current` before, so the
  /// marks changed.
  bool mark(String key) {
    final index = _index(key);
    final byte = index >> 3;
    final bit = 1 << (index & 7);
    if (_current[byte] & bit != 0) return false;
    _current[byte] |= bit;
    return true;
  }

  /// Whether [key]'s bit is set in either set.
  bool isMarked(String key) {
    final index = _index(key);
    final byte = index >> 3;
    final bit = 1 << (index & 7);
    return (_current[byte] | _previous[byte]) & bit != 0;
  }

  /// Ages the marks by one turn: `previous` is dropped, `current` becomes
  /// `previous` and a new empty `current` starts.
  void turn() {
    _previous = _current;
    _current = Uint8List(bits >> 3);
    turnBytes = 0;
  }

  /// Takes the object count of a walk. The size changes only when the count
  /// asks for a size at least four times larger or smaller than the one in
  /// use, and then both sets start empty: the keys are not known, so no mark
  /// can move to its new bit. True when it changed.
  bool resizeFor(int objects) {
    final wanted = bitsFor(objects);
    if (wanted < bits * 4 && wanted * 4 > bits) return false;
    bits = wanted;
    _current = Uint8List(bits >> 3);
    _previous = Uint8List(bits >> 3);
    return true;
  }
}
