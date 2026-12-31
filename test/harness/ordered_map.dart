import 'dart:collection';

/// A map whose keys stand in order. No call goes through all of them, which would
/// be a fake's own block where a layer above it is measured.
final class OrderedMap<V extends Object> extends MapBase<String, V> {
  final Map<String, V> _values = {};
  final List<String> _order = [];

  /// How many keys, from the first, [holds] is true of. It is true of none behind
  /// one it is false of.
  int _countWhile(bool Function(String key) holds) {
    var low = 0;
    var high = _order.length;
    while (low < high) {
      final middle = (low + high) ~/ 2;
      if (holds(_order[middle])) {
        low = middle + 1;
      } else {
        high = middle;
      }
    }
    return low;
  }

  /// Where [key] stands, or would stand.
  int _placeOf(String key) => _countWhile((held) => held.compareTo(key) < 0);

  /// The keys that begin with [prefix] at this moment, in order.
  List<String> keysUnder(String prefix) => _order.sublist(
    _placeOf(prefix),
    _countWhile((key) => key.compareTo(prefix) < 0 || key.startsWith(prefix)),
  );

  @override
  Iterable<String> get keys => _order;

  @override
  int get length => _order.length;

  @override
  bool containsKey(Object? key) => _values.containsKey(key);

  @override
  V? operator [](Object? key) => _values[key];

  @override
  void operator []=(String key, V value) {
    if (!_values.containsKey(key)) _order.insert(_placeOf(key), key);
    _values[key] = value;
  }

  @override
  V? remove(Object? key) {
    final value = _values.remove(key);
    if (value != null) _order.removeAt(_placeOf(key! as String));
    return value;
  }

  @override
  void clear() {
    _values.clear();
    _order.clear();
  }
}
