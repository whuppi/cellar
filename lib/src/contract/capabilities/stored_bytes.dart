import 'dart:async';

/// What a backend says about the stored bytes of the objects it holds.
///
/// "Stored bytes" is exactly what `StorageBackend.listPage` answers as
/// `ObjectEntry.storedBytes` for a key, on the same backend at the same
/// moment. A key that a listing does not return (a sidecar, a write temp, a
/// part of a body) has none and is never reported.
///
/// Closed: no minor adds a subtype.
sealed class StoredBytesReport {
  /// Base of the three reports.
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

/// A mutation of [key] is about to commit; the object takes [before] stored
/// bytes now (0: no object). Exactly one [StoredBytesChanged] or
/// [StoredBytesUnknown] for the key follows.
final class StoredBytesChanging extends StoredBytesReport {
  /// A notice that the object at [key], which takes [before] bytes, is about
  /// to change.
  const StoredBytesChanging(this.key, {required this.before});

  /// The key of the object.
  final String key;

  /// The stored bytes before the mutation; 0 when there is no object.
  final int before;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is StoredBytesChanging &&
          key == other.key &&
          before == other.before;

  @override
  int get hashCode => Object.hash(key, before);

  @override
  String toString() => 'StoredBytesChanging($key, $before)';
}

/// The stream of what a backend did to its stored bytes, offered as
/// `BackendCapabilities.storedBytes`.
///
/// The law of a report:
///
/// - A notice, [StoredBytesChanging], is made inside the key's commit queue,
///   after `before` is read and before the first step that can change what a
///   listing answers for the key, synchronously.
/// - Every notice is closed, on every path: by a [StoredBytesChanged] once the
///   commit point has passed (with `after == before` when the mutation failed
///   before it and nothing changed), or by a [StoredBytesUnknown] when the
///   backend cannot say what happened. A failure after the commit point still
///   closes the notice with what is true.
/// - A mutation that changes nothing a listing answers and never starts a
///   commit (a refused key, a failure before `before` is read) makes neither.
///   A delete of a key that does not exist makes neither on the filesystem
///   and the part store; on IndexedDB it makes a notice and closes it with 0
///   before and after.
/// - The closing [StoredBytesChanged] is made before the mutation's future
///   completes, synchronously. A caller that awaits a write and then asks a
///   listener's total sees the write in it.
/// - Reports for one key arrive in the order the mutations committed. The size
///   is read inside the key's commit queue, never before it, so each one's
///   `before` is the previous one's `after`, unless another instance or a
///   delete of a prefix changed the key between the two.
/// - A change of many keys by an amount the backend does not measure is
///   reported as [StoredBytesUnknown] before the work starts and again after
///   it ends, so a count that began in between is spoiled by the second.
/// - A listener that throws does not fail the mutation and does not stop the
///   other listeners; the error goes to the zone's uncaught-error handler.
///
/// A listener never relies on when a listing changes relative to a report:
/// the notice names the key before any listing can show the change.
///
/// No 2.x release adds a member or a parameter here. A new ability is a new
/// capability, or a second interface that extends this one.
abstract interface class StoredBytesReporter {
  /// Calls [onReport] for every report from now on; the function it answers
  /// stops that.
  void Function() listen(void Function(StoredBytesReport report) onReport);
}

/// What a backend of your own uses to offer the capability: call [changed]
/// and [unknown] where the mutation commits, and offer this object as
/// `BackendCapabilities.storedBytes`.
final class StoredBytesEmitter implements StoredBytesReporter {
  final List<void Function(StoredBytesReport)> _listeners = [];

  /// Gives notice that the object at [key], which takes [before] stored
  /// bytes, is about to change. Call it inside the key's commit queue before
  /// the first step that can change a listing, and close it with [changed] or
  /// [unknown] on every path.
  void changing(String key, {required int before}) =>
      _deliver(StoredBytesChanging(key, before: before));

  /// Reports that the object at [key] went from [before] to [after] stored
  /// bytes, and closes the notice for it. It is delivered also when the two
  /// are equal: a mutation that changed nothing closes its notice with it.
  void changed(String key, {required int before, required int after}) =>
      _deliver(StoredBytesChanged(key, before: before, after: after));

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
