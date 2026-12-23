import 'package:cellar/src/contract/capabilities/stored_bytes.dart';
import 'package:cellar/src/contract/list_page.dart';

/// The count of one walk of a bucket, kept beside the writes that run while
/// it reads pages.
///
/// A listing is unordered and its cursor opaque, so the walk cannot ask
/// whether it has passed a key. Instead it counts every key it meets that no
/// report has named, takes the size of a named key from the reports, and
/// settles each named key at the end: [total] is exact except when [spoiled]
/// or when a key that existed was deleted before the walk met it again, which
/// the walk cannot tell from a key it counted before the delete.
class WalkTracker {
  /// A count that follows at most [maxTouched] keys by name.
  WalkTracker(this.maxTouched);

  /// The most keys followed by name.
  final int maxTouched;

  /// Stored bytes of the keys the walk met before any report named them.
  int sum = 0;

  /// An amount was not measured, or more keys were named than [maxTouched].
  bool spoiled = false;

  /// A report that gives no amount arrived while the walk ran.
  bool unknownSeen = false;

  final Map<String, _Touch> _touched = {};
  String? _ownKey;
  int _ownCounted = 0;

  /// The walk met [entry].
  void met(ObjectEntry entry) {
    final touch = _touched[entry.key];
    if (touch != null) {
      touch.metAfter = true;
    } else {
      sum += entry.storedBytes;
    }
  }

  /// The runner is about to delete [entry], which the walk counted: the
  /// reports of its key adjust [sum] directly. A key some report already
  /// named is settled at the end like any other.
  void holdOwn(ObjectEntry entry) {
    if (_touched.containsKey(entry.key)) return;
    _ownKey = entry.key;
    _ownCounted = entry.storedBytes;
  }

  /// The eviction of the key held by [holdOwn] has ended.
  void releaseOwn() => _ownKey = null;

  /// Follows the keys of [open], notices that no report has closed yet.
  void follow(Map<String, int> open) {
    for (final MapEntry(:key, :value) in open.entries) {
      final touch = _touch(key, value);
      if (touch != null) touch.pending = true;
    }
  }

  /// A mutation of the key is about to commit: from now on the walk takes the
  /// key's size from the reports, before any listing can show the change.
  void changing(StoredBytesChanging report) {
    if (report.key == _ownKey) return;
    final touch = _touch(report.key, report.before);
    if (touch != null) touch.pending = true;
  }

  /// A change the backend reports while the walk reads.
  void changed(StoredBytesChanged report) {
    if (report.key == _ownKey) {
      sum += report.after - _ownCounted;
      _ownCounted = report.after;
      return;
    }
    final touch = _touch(report.key, report.before);
    if (touch == null) return;
    touch.pending = false;
    touch.after = report.after;
    if (report.after == 0 && !touch.metAfter) touch.wasGone = true;
  }

  /// The record of [key], made with [firstBefore] when there is none; null
  /// (and the walk is spoiled) when [maxTouched] keys are followed already.
  _Touch? _touch(String key, int firstBefore) {
    final touch = _touched[key];
    if (touch != null) return touch;
    if (_touched.length >= maxTouched) {
      spoiled = true;
      return null;
    }
    return _touched[key] = _Touch(firstBefore);
  }

  /// The bytes the bucket holds, as far as the walk and the reports say.
  int get total {
    var total = sum;
    for (final touch in _touched.values) {
      total += touch.after - (touch.metAfter ? 0 : touch.firstBefore);
    }
    return total;
  }

  /// Whether [total] is the bucket's size: not spoiled, and no key that
  /// existed was deleted without the walk meeting it afterwards.
  bool get isExact =>
      !spoiled &&
      !_touched.values.any(
        (touch) =>
            touch.pending ||
            (!touch.metAfter && touch.firstBefore > 0 && touch.wasGone),
      );
}

/// What the reports of one key said during a walk.
class _Touch {
  _Touch(this.firstBefore) : after = firstBefore;

  final int firstBefore;
  int after;
  bool metAfter = false;
  bool wasGone = false;

  /// A notice for the key is open: its commit has not said what it did.
  bool pending = false;
}
