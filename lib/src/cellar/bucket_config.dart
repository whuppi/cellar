import 'package:cellar/src/cellar/lifecycle.dart';
import 'package:cellar/src/core/durability.dart';

/// Configuration for a bucket in `Cellar`.
///
/// A bucket is a named, logically-separated section of storage. Each
/// bucket may have an optional [Lifecycle] policy controlling eviction,
/// an `osBackup` flag controlling whether the OS backs it up, and a
/// [Durability] level controlling what a power cut may take back.
///
/// ```dart
/// BucketConfig()                                              // permanent, backed up
/// BucketConfig(lifecycle: Lifecycle.cache(maxBytes: 100<<20)) // 100MB cache
/// BucketConfig(lifecycle: Lifecycle.scratch())                // wipe on open
/// BucketConfig(osBackup: false)                               // skip iCloud
/// BucketConfig(durability: Durability.strict)                 // survive power cuts
/// ```
class BucketConfig {
  /// Defaults: no lifecycle rules, participates in OS backup, relaxed
  /// durability.
  const BucketConfig({
    this.lifecycle,
    this.osBackup = true,
    this.durability = Durability.relaxed,
  });

  /// Eviction rules. Null means the bucket is permanent (no eviction).
  final Lifecycle? lifecycle;

  /// Whether the OS should back up this bucket's contents.
  ///
  /// Default `true` — the safe default; user data ends up in iCloud
  /// backup on iOS and Time Machine on macOS as expected.
  ///
  /// Set `false` for buckets that hold regenerable data (cache,
  /// scratch, downloaded models) so they don't waste the user's iCloud
  /// quota.
  ///
  /// **Per-platform reality:**
  /// - iOS: real effect — `kCFURLIsExcludedFromBackupKey` is set on the
  ///   bucket root via CFURL (in-sandbox; no
  ///   process spawning involved).
  /// - macOS: real effect — `tmutil addexclusion` on the bucket root
  ///   (the supported Time Machine exclusion).
  /// - Android: no-op. Android backup is per-app via `android:allowBackup`
  ///   in the manifest; cellar can't opt one folder out from another.
  /// - Linux, Windows: no-op (no equivalent concept).
  /// - Web: no-op (IndexedDB has no concept of OS-level backup).
  /// - `Cellar.atPath`: respects this flag on iOS/macOS, no-op elsewhere.
  ///
  /// Independent of `Lifecycle.osManaged` — you can have a permanent
  /// bucket (no lifecycle) that's backup-excluded, or a cache
  /// bucket that IS backed up. Different axes.
  final bool osBackup;

  /// What a power cut may take back from this bucket's writes.
  ///
  /// [Durability.relaxed] (the default) never leaves a corrupt object but
  /// may lose the last writes before a cut. [Durability.strict] also keeps
  /// every write that has returned, at a higher cost per write on Apple
  /// platforms.
  ///
  /// On web the level is the `durability` option of every write
  /// transaction: `strict` asks the browser to wait for the disk before it
  /// reports the commit, `relaxed` lets it answer sooner. A browser may
  /// still evict an origin's data whatever the level.
  final Durability durability;
}

/// Default bucket name used when `Cellar` is constructed without a
/// `buckets:` map. Apps that don't need multi-bucket storage just
/// use this implicitly.
const String defaultBucketName = 'default';

/// Validates a bucket name.
///
/// Names must match `[a-z][a-z0-9_]*`. Reserved prefix: `system_`.
/// Throws [ArgumentError] on invalid input.
void validateBucketName(String name) {
  if (name.isEmpty) {
    throw ArgumentError.value(name, 'bucketName', 'must not be empty');
  }
  if (name.startsWith('system_')) {
    throw ArgumentError.value(
      name,
      'bucketName',
      'bucket names beginning with "system_" are reserved for cellar internals',
    );
  }
  final pattern = RegExp(r'^[a-z][a-z0-9_]*$');
  if (!pattern.hasMatch(name)) {
    throw ArgumentError.value(
      name,
      'bucketName',
      'must match [a-z][a-z0-9_]* (lowercase letters, digits, underscores; '
          'must start with a letter)',
    );
  }
}
