import 'dart:async';

/// What a backend says about the stored bytes of the objects it holds.
///
/// "Stored bytes" is exactly what `StorageBackend.listPage` answers as
/// `ObjectEntry.storedBytes` for a key, on the same backend at the same
/// moment. A key that a listing does not return (a sidecar, a write temp, a
/// chunk record, a hidden decrypt temp) has none and is never reported.
sealed class StoredBytesReport {
  /// Base of the two reports.
  const StoredBytesReport();
}

/// The object at [key] took [before] stored bytes and now takes [after];
/// 0 means no object.
final class StoredBytesChanged extends StoredBytesReport {
  /// A report that the object at [key] went from [before] to [after] bytes.
  const StoredBytesChanged(
    this.key, {
    required this.before,
    required this.after,
  });

  /// The key of the object.
  final String key;

  /// The stored bytes before the mutation; 0 when there was no object.
  final int before;

  /// The stored bytes after the mutation; 0 when there is no object.
  final int after;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is StoredBytesChanged &&
          key == other.key &&
          before == other.before &&
          after == other.after;

  @override
  int get hashCode => Object.hash(key, before, after);

  @override
  String toString() => 'StoredBytesChanged($key, $before -> $after)';
}

/// Objects whose keys begin with [prefix] (a raw string prefix; the empty
/// prefix is every key) changed by an amount the backend did not measure.
final class StoredBytesUnknown extends StoredBytesReport {
  /// A report that the objects under [prefix] changed by an unknown amount.
  const StoredBytesUnknown(this.prefix);

  /// The raw string prefix of the keys that changed.
  final String prefix;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is StoredBytesUnknown && prefix == other.prefix;

  @override
  int get hashCode => prefix.hashCode;

  @override
  String toString() => 'StoredBytesUnknown("$prefix")';
}

/// The stream of what a backend did to its stored bytes, offered as
/// `BackendCapabilities.storedBytes`.
///
/// The law of a report:
///
/// - It is made after the mutation's commit point and before the mutation's
///   future completes, synchronously. A caller that awaits a write and then
///   asks a listener's total sees the write in it. A listing that returns an
///   object's new size was answered after the report for it was delivered.
/// - It is made if and only if a listing would now answer differently. A
///   mutation that failed before its commit point reports nothing. A
///   mutation that failed after it (a flush that fails after the rename) has
///   reported.
/// - Reports for one key arrive in the order the mutations committed, and
///   each one's `before` is the previous one's `after`: the size is read
///   inside the key's commit queue, never before it.
/// - A listener that throws does not fail the mutation and does not stop the
///   other listeners; the error goes to the zone's uncaught-error handler.
abstract interface class StoredBytesReporter {
  /// Calls [onReport] for every report from now on; the function it answers
  /// stops that.
  void Function() listen(void Function(StoredBytesReport report) onReport);
}

/// What a backend of your own uses to offer the capability: call [changed]
/// and [unknown] where the mutation commits, and offer this object as
/// `BackendCapabilities.storedBytes`.
final class StoredBytesReports implements StoredBytesReporter {
  final List<void Function(StoredBytesReport)> _listeners = [];

  /// Reports that the object at [key] went from [before] to [after] stored
  /// bytes. Reports nothing when the two are equal.
  void changed(String key, {required int before, required int after}) {
    if (before == after) return;
    _deliver(StoredBytesChanged(key, before: before, after: after));
  }

  /// Reports that the objects under [prefix] changed by an amount that was
  /// not measured.
  void unknown(String prefix) => _deliver(StoredBytesUnknown(prefix));

  @override
  void Function() listen(void Function(StoredBytesReport report) onReport) {
    _listeners.add(onReport);
    return () => _listeners.remove(onReport);
  }

  void _deliver(StoredBytesReport report) {
    for (final listener in List.of(_listeners)) {
      try {
        listener(report);
      } catch (error, stack) {
        Zone.current.handleUncaughtError(error, stack);
      }
    }
  }
}
