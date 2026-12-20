/// A write a cellar just finished, announced on `Cellar.changes`.
///
/// The event arrives after the backend call returned, so a listener that
/// re-reads the key sees the new bytes.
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
