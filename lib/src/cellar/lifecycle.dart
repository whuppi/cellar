import 'dart:async';

import 'package:cellar/src/core/list_page.dart';

/// Why the lifecycle runner deleted an object.
enum EvictionReason {
  /// The object was older than [Lifecycle.maxAge].
  maxAge,

  /// The bucket held more than [Lifecycle.maxBytes], and this was among the
  /// oldest objects.
  maxBytes,

  /// The application asked for the bucket to shrink (`Cellar.shrinkTo`).
  shrinkTo,
}

/// Lifecycle policy attached to a bucket.
///
/// Governs when stored items get evicted. Cellar runs a single background
/// timer per `Cellar` instance; on each tick it evaluates each bucket's
/// lifecycle and evicts items that violate the rules.
///
/// All rules run on every backend (local, IndexedDB, custom, atPath) — the
/// same evaluation logic. This is the load-bearing eviction story; OS-level
/// eviction (when [osManaged] is true on iOS/Android) is a bonus on top.
///
/// ## Common patterns — use the factory shortcuts
///
/// ```dart
/// Lifecycle.cache(maxBytes: 100 * 1024 * 1024)
/// Lifecycle.scratch()
/// ```
///
/// For custom rules, use the base constructor directly.
class Lifecycle {
  /// A policy with no [maxBytes], [maxAge], or [wipeOnOpen] has no rules
  /// and never evicts.
  ///
  /// [enforceOnWrite] needs a [maxBytes]; [evictTo] needs one too and may not
  /// be above it or negative. `Cellar.open` throws [ArgumentError] for a
  /// policy that breaks these (a `const` policy checks them as an assert).
  const Lifecycle({
    this.maxBytes,
    this.maxAge,
    this.wipeOnOpen = false,
    this.runInterval = const Duration(hours: 1),
    this.osManaged = false,
    this.canEvict,
    this.onEvicted,
    this.enforceOnWrite = false,
    this.evictTo,
  }) : assert(
         !enforceOnWrite || maxBytes != null,
         'enforceOnWrite needs a maxBytes',
       ),
       assert(
         evictTo == null ||
             (maxBytes != null && evictTo >= 0 && evictTo <= maxBytes),
         'evictTo needs a maxBytes, and must lie between 0 and it',
       );

  /// Cache-style lifecycle. Bounded by [maxBytes] and/or [maxAge]; OS may
  /// also evict on iOS/Android by default.
  ///
  /// ```dart
  /// Lifecycle.cache(maxBytes: 100 * 1024 * 1024)            // 100MB cap
  /// Lifecycle.cache(maxAge: Duration(days: 7))              // age cap
  /// Lifecycle.cache(maxBytes: 50 * 1024 * 1024, osManaged: false)  // no OS interference
  /// Lifecycle.cache(maxBytes: 50 * 1024 * 1024, enforceOnWrite: true)  // kept as written
  /// ```
  const Lifecycle.cache({
    this.maxBytes,
    this.maxAge,
    this.runInterval = const Duration(hours: 1),
    this.osManaged = true,
    this.canEvict,
    this.onEvicted,
    this.enforceOnWrite = false,
    this.evictTo,
  }) : wipeOnOpen = false,
       assert(
         !enforceOnWrite || maxBytes != null,
         'enforceOnWrite needs a maxBytes',
       ),
       assert(
         evictTo == null ||
             (maxBytes != null && evictTo >= 0 && evictTo <= maxBytes),
         'evictTo needs a maxBytes, and must lie between 0 and it',
       );

  /// Scratch-style lifecycle. Wipes the bucket every time `Cellar.open`
  /// runs. For in-progress work that should never survive an app restart.
  const Lifecycle.scratch({this.osManaged = true})
    : maxBytes = null,
      maxAge = null,
      wipeOnOpen = true,
      runInterval = const Duration(hours: 1),
      canEvict = null,
      onEvicted = null,
      enforceOnWrite = false,
      evictTo = null;

  /// Total bytes cap, counted as the bucket stores them (an encrypted object
  /// counts its stored size, not the length a read returns). When exceeded,
  /// oldest items are evicted until the bucket holds at most [evictTo]. Null
  /// means no size cap.
  ///
  /// Without [enforceOnWrite] the cap is met at the end of a pass: on the
  /// timer, or when the application calls `Cellar.runLifecycle`, and a
  /// bucket can grow past it between passes. With it, a write that takes the
  /// bucket over the cap starts a pass at once; the write does not wait for
  /// it, so the bucket can exceed the cap by what is written while that pass
  /// runs. Objects that [canEvict] keeps count: when they alone exceed the
  /// cap, the bucket stays over it and each new object goes at once (see
  /// [canEvict]).
  final int? maxBytes;

  /// Start a pass as soon as a write takes the bucket over [maxBytes], so the
  /// cap holds between timer passes too. Needs [maxBytes].
  ///
  /// The runner knows the bucket's stored bytes from the backend's reports,
  /// and counts the bucket with one walk after open (and after a bulk delete
  /// the backend cannot measure). A write that leaves the bucket within the
  /// cap causes no listing and no call of the store. A write that takes it
  /// over starts a pass that does not block the write; any number of writes
  /// during a pass make one more pass. A pass that fails is reported through
  /// `Cellar.onEvictionError` with a null key, and the next write that grows
  /// the bucket asks again.
  ///
  /// When the objects that [canEvict] keeps alone exceed [maxBytes], every new
  /// object is evicted as soon as it is written, at the cost of one walk for
  /// each write; pin less than the cap.
  ///
  /// `Cellar.open` throws [UnsupportedError] when the bucket's backend does
  /// not report its stored bytes (a backend of your own that offers no
  /// `BackendCapabilities.storedBytes`): there is nothing to enforce on.
  final bool enforceOnWrite;

  /// The size a pass that found the bucket over [maxBytes] evicts down to.
  /// Null means [maxBytes] without [enforceOnWrite], and nine tenths of it
  /// (`maxBytes - maxBytes ~/ 10`) with it.
  ///
  /// With [enforceOnWrite], a bucket evicted exactly to its cap would start a
  /// pass, and so a walk of the whole bucket, for every write after that. The
  /// gap lets one walk buy room for a tenth of the cap. Set [evictTo] equal
  /// to [maxBytes] to have none. A write that lands while the pass runs can
  /// leave the bucket between [evictTo] and [maxBytes] when it ends: a pass
  /// does not chase a writer once the bucket is within its cap.
  final int? evictTo;

  /// Items older than this (by `ObjectInfo.lastModified`) are evicted.
  /// Null means no age cap.
  final Duration? maxAge;

  /// Wipe the whole bucket when `Cellar.open` runs. Useful for
  /// scratch / temp buckets that should never survive an app restart.
  final bool wipeOnOpen;

  /// How often the lifecycle runner checks the bucket. Default: 1 hour.
  /// Multiple buckets share a single timer that fires at the shortest
  /// `runInterval` across configured buckets.
  final Duration runInterval;

  /// On iOS and Android, place the bucket under a directory the OS may
  /// also evict (`getApplicationCacheDirectory()` / `getTemporaryDirectory()`).
  /// The OS *may* delete contents under storage pressure (it's a "may," not
  /// a "will" — see path_provider docs).
  ///
  /// **No-op on macOS, Linux, Windows, web, custom backends, atPath.** Those
  /// platforms either don't auto-evict (desktop, openAtPath), don't have
  /// per-bucket control (web's origin-wide IndexedDB quota), or don't
  /// have an OS lifecycle concept (a remote store). The flag is accepted for API
  /// uniformity; it changes nothing on those platforms.
  ///
  /// Cellar's lifecycle rules ([maxBytes], [maxAge], [wipeOnOpen]) run on
  /// every backend regardless. OS eviction is a bonus, not a contract.
  final bool osManaged;

  /// Asked before an object is evicted, for any reason; answering false
  /// keeps it. A kept object still counts toward [maxBytes], so a bucket
  /// whose objects all stay ends a pass over the cap, without an error.
  ///
  /// With [enforceOnWrite], when the objects you keep alone exceed
  /// [maxBytes], every new object is evicted as soon as it is written, at the
  /// cost of one walk for each write. Keep less than the cap.
  ///
  /// The entry's key is the key the caller wrote. The runner asks for many
  /// objects on every pass, so the answer should be cheap. A call that
  /// throws fails the pass.
  final FutureOr<bool> Function(ObjectEntry entry)? canEvict;

  /// Called once for each object the runner deleted, after the delete, with
  /// the bucket's name and the key the caller wrote. A callback that throws
  /// is reported through `Cellar.onEvictionError` with the object's key and
  /// does not stop the pass.
  final void Function(String bucket, ObjectEntry entry, EvictionReason reason)?
  onEvicted;

  /// True if any rule is configured. Used internally to skip the runner
  /// for buckets with no policy.
  bool get hasRules => maxBytes != null || maxAge != null || wipeOnOpen;
}
