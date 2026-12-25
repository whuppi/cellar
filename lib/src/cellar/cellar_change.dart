import 'package:cellar/src/contract/errors.dart';

/// A change a cellar made to its store, announced on `Cellar.changes`.
///
/// An event means the key or prefix may have changed. A call that fails after
/// it began to change the store announces too. The event arrives after the
/// backend call returned, so a listener that re-reads the key sees the new
/// bytes. Closed: no minor adds a subtype.
///
/// Keys and prefixes are spelled the way the caller spelled them, before
/// `Cellar.keyPrefix` is applied. [bucket] is the resolved bucket name —
/// the `bucket:` argument, or `Cellar.defaultBucket` when it was omitted.
sealed class CellarChange {
  /// Announce a change in [bucket], the resolved bucket name.
  const CellarChange(this.bucket);

  /// The resolved bucket the change landed in.
  final String bucket;

  /// Whether this change covers [key] in [bucket], both unprefixed.
  bool touches(String key, {required String bucket});
}

/// One key changed: a write, a metadata update, a delete, a copy target,
/// one object a lifecycle pass evicted.
final class KeyChanged extends CellarChange {
  /// Announce that [key] changed in [bucket].
  const KeyChanged(super.bucket, this.key);

  /// The key the caller passed, without `Cellar.keyPrefix`.
  final String key;

  @override
  bool touches(String key, {required String bucket}) =>
      bucket == this.bucket && key == this.key;
}

/// Every key under a prefix changed: a prefix delete, a bucket clear, a
/// bucket move. The empty prefix means the whole bucket. A lifecycle
/// pass is not one of these — it names each key it evicted.
final class PrefixChanged extends CellarChange {
  /// Announce that everything under [prefix] changed in [bucket].
  const PrefixChanged(super.bucket, this.prefix);

  /// The prefix the caller passed, without `Cellar.keyPrefix`.
  final String prefix;

  @override
  bool touches(String key, {required String bucket}) =>
      bucket == this.bucket && key.startsWith(prefix);
}

/// Runs [change], one call of the facade that changes the store, and hands
/// [events] to [announce]: when the call returns, and when it fails after it
/// may have begun to change the store. A failure that comes before the store
/// is touched announces nothing: a bad argument, an invalid or too long key, a
/// key conflict, a missing capability, a store that a newer build holds, a
/// closed cellar, and, for a call that names one key ([singleKey]), a failed
/// condition and a missing encryption layer, which are checked before its
/// change.
Future<void> announcingChange(
  Future<void> Function() change,
  List<CellarChange> events,
  void Function(CellarChange change) announce, {
  bool singleKey = false,
}) async {
  try {
    await change();
  } catch (error, stack) {
    if (_mayHaveChanged(error, singleKey: singleKey)) {
      events.forEach(announce);
    }
    Error.throwWithStackTrace(error, stack);
  }
  events.forEach(announce);
}

bool _mayHaveChanged(Object error, {required bool singleKey}) {
  if (error is PreconditionFailedError) return !singleKey;
  // A bulk call meets the first encrypted object it cannot carry after it has
  // carried others.
  if (error is CapabilityMissingError && error.capability == 'encryption') {
    return !singleKey;
  }
  return error is! ArgumentError &&
      error is! InvalidKeyError &&
      error is! KeyConflictError &&
      error is! CapabilityMissingError &&
      error is! IncompatibleStoreError &&
      error is! StateError;
}
