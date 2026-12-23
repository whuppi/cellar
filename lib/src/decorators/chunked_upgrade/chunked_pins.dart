/// The pins of one instance on its old objects. An open stream of an old
/// object pins its key, and a removal that a pin holds back is owed until the
/// last pin of the key ends. Not shared between instances.
library;

/// The pins of an instance, and the keys owed a removal.
final class OldPins {
  final Map<String, int> _open = {};
  final Set<String> _owed = {};

  /// Whether a stream of [key] is open.
  bool isPinned(String key) => _open.containsKey(key);

  /// Counts one more open stream of [key].
  void pin(String key) => _open[key] = (_open[key] ?? 0) + 1;

  /// Ends one stream of [key]; true when it was the last.
  bool unpin(String key) {
    final count = _open[key]! - 1;
    if (count > 0) {
      _open[key] = count;
      return false;
    }
    _open.remove(key);
    return true;
  }

  /// Records that [key] owes a removal that a pin held back.
  void owe(String key) => _owed.add(key);

  /// Whether [key] owes a removal.
  bool isOwed(String key) => _owed.contains(key);

  /// Clears the debt of [key].
  void clearOwed(String key) => _owed.remove(key);

  /// Whether any key owes a removal.
  bool get anyOwed => _owed.isNotEmpty;

  /// The keys that owe a removal, in no order.
  List<String> get owedKeys => _owed.toList();
}
