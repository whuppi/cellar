import 'dart:math';

import 'package:cellar/src/contract/list_page.dart';
import 'package:meta/meta.dart';

/// The oldest objects a walk has seen that may be evicted, ordered by
/// `(age date, lastModified, key)`: the entry's `ObjectInfo.agedFrom` where it
/// has one, else its `lastModified`; never more than [capacity], and, when [need] is
/// set, no entry that the older ones already cover: the entries older than
/// the newest one held sum to less than [need] bytes.
///
/// While a walk offers entries, the set is a binary max-heap whose top is the
/// newest entry held, so an offer costs a logarithm of the entries held, not
/// a move of them. [finish] sorts what is left once, and [takeOldest] then
/// answers them oldest first.
@visibleForTesting
class EvictionCandidates {
  /// Candidates of at most [capacity] entries, cut by [need] when it is set.
  EvictionCandidates(
    this.capacity, {
    this.need,
    this.ceiling,
    this.stampCeiling,
  });

  /// The most entries held.
  final int capacity;

  /// The stored bytes the pass must free, or null when it does not know.
  final int? need;

  /// The pass's clock: an entry dated after it ranks as dated at it, so an
  /// object written by a clock that was ahead goes after every entry dated now
  /// or earlier, as an entry written recently would.
  final DateTime? ceiling;

  /// The pass's believed time: an entry's age stamp is ranked against this
  /// instead of [ceiling]. With a trusted source it is the trusted time, which
  /// need not agree with the device's clock; null means [ceiling].
  final DateTime? stampCeiling;

  final List<ObjectEntry> _items = [];
  int _bytes = 0;
  bool _sorted = false;
  int _next = 0;
  int _comparisons = 0;

  /// How many entry comparisons this set has made.
  @visibleForTesting
  int get comparisons => _comparisons;

  /// The most entries held at once, before the need bound trimmed them.
  int largestHeld = 0;

  /// An entry was left out only because older ones covered [need]. The pass
  /// takes a walk of failed deletes as a reason to walk again then.
  bool leftOutByNeed = false;

  /// An entry was left out because [capacity] entries were held already.
  bool leftOutByCapacity = false;

  /// Whether [takeOldest] has an entry to give.
  bool get isNotEmpty => _next < _items.length;

  DateTime _rankOf(ObjectEntry entry) {
    final stamp = entry.info?.agedFrom;
    if (stamp != null) return _capped(stamp, stampCeiling ?? ceiling);
    return _capped(entry.lastModified, ceiling);
  }

  DateTime _capped(DateTime time, DateTime? cap) =>
      cap != null && time.isAfter(cap) ? cap : time;

  int _compare(ObjectEntry a, ObjectEntry b) {
    _comparisons++;
    final byStamp = _rankOf(a).compareTo(_rankOf(b));
    if (byStamp != 0) return byStamp;
    final byModified = _capped(
      a.lastModified,
      ceiling,
    ).compareTo(_capped(b.lastModified, ceiling));
    return byModified != 0 ? byModified : a.key.compareTo(b.key);
  }

  /// Whether [entry] belongs among the oldest the pass needs: it is older
  /// than the newest held, or there is room and the entries held do not cover
  /// [need] yet.
  bool wouldTake(ObjectEntry entry) {
    assert(!_sorted, 'the set was finished');
    if (_items.isEmpty || _compare(entry, _items.first) < 0) return true;
    if (_items.length >= capacity) {
      leftOutByCapacity = true;
      return false;
    }
    final need = this.need;
    if (need != null && _bytes >= need) {
      leftOutByNeed = true;
      return false;
    }
    return true;
  }

  /// Offers [entry]: it is kept unless it is among the newest of more than
  /// [capacity] entries, or the older ones cover [need] without it.
  void add(ObjectEntry entry) {
    assert(!_sorted, 'the set was finished');
    _items.add(entry);
    _siftUp(_items.length - 1);
    _bytes += entry.storedBytes;
    if (_items.length > capacity) {
      _dropNewest();
      leftOutByCapacity = true;
    }
    largestHeld = max(largestHeld, _items.length);
    final need = this.need;
    if (need == null) return;
    while (_items.length > 1 && _bytes - _items.first.storedBytes >= need) {
      _dropNewest();
      leftOutByNeed = true;
    }
  }

  /// Ends the offers: sorts the entries held, oldest first, for [takeOldest].
  void finish() {
    _items.sort(_compare);
    _sorted = true;
  }

  /// The oldest entry left. Call [finish] first.
  ObjectEntry takeOldest() {
    assert(_sorted, 'finish the set before taking from it');
    return _items[_next++];
  }

  void _dropNewest() {
    final newest = _items.first;
    final last = _items.removeLast();
    if (_items.isNotEmpty) {
      _items[0] = last;
      _siftDown(0);
    }
    _bytes -= newest.storedBytes;
  }

  void _siftUp(int index) {
    final entry = _items[index];
    var child = index;
    while (child > 0) {
      final parent = (child - 1) >> 1;
      if (_compare(_items[parent], entry) >= 0) break;
      _items[child] = _items[parent];
      child = parent;
    }
    _items[child] = entry;
  }

  void _siftDown(int index) {
    final entry = _items[index];
    var parent = index;
    while (true) {
      var child = 2 * parent + 1;
      if (child >= _items.length) break;
      if (child + 1 < _items.length &&
          _compare(_items[child + 1], _items[child]) > 0) {
        child++;
      }
      if (_compare(_items[child], entry) <= 0) break;
      _items[parent] = _items[child];
      parent = child;
    }
    _items[parent] = entry;
  }
}
