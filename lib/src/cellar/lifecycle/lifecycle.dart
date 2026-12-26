import 'dart:async';

import 'package:cellar/src/contract/list_page.dart';
import 'package:meta/meta.dart';

/// Why the lifecycle runner deleted an object.
///
/// A minor version may add a value; switch with a default.
enum EvictionReason {
  /// The object was older than [Lifecycle.maxAge].
  maxAge,

  /// The bucket held more than [Lifecycle.maxBytes], and this was among the
  /// oldest objects.
  maxBytes,

  /// The application asked for the bucket to shrink (`Cellar.shrinkTo`).
  shrinkTo,
}

/// The order in which a pass that must free bytes picks the objects to evict.
/// It never changes `Lifecycle.maxAge`, which evicts an object that is too old
/// whether it was read or not.
///
/// A minor version may add a value; switch with a default.
enum EvictionOrder {
  /// The oldest written object goes first, read or not. An image shown every
  /// day goes before one fetched once yesterday, once it was written first.
  /// Among objects of equal age no order is promised. An object's age counts
  /// from the moment its write was called, not from its commit.
  oldestFirst,

  /// An object the application read recently stays; among the others the
  /// oldest written goes first.
  ///
  /// A read of an object (`Cellar.read`, `readStream`, `readRange` and
  /// `materialize`) marks its key, and a marked object is not evicted for size
  /// while the mark lasts. A mark lasts two turnovers of the bucket: the
  /// bucket turns over each time it has evicted for size, in any pass
  /// (`Cellar.shrinkTo` included), as many bytes as its own target:
  /// [Lifecycle.evictTo], else nine tenths of [Lifecycle.maxBytes] with
  /// [Lifecycle.enforceOnWrite], else [Lifecycle.maxBytes]; a bucket with no
  /// `maxBytes` turns over at the stored bytes it held when the pass began.
  /// A mark made before the turnover before last is gone. An object read at
  /// least once in every turnover stays. When every object left is marked and
  /// the bucket is still over its target, the pass turns the marks over at
  /// once, twice at most, and then evicts the oldest written, so a mark never
  /// holds a bucket over its limit. `head`, `exists` and listings are not
  /// reads.
  ///
  /// Marking a key writes nothing and touches no
  /// object: it only sets one bit of a table in memory. The table is saved
  /// in a small record of the bucket, now and then and when the cellar closes,
  /// and loaded again by the next `Cellar.open`; a process that dies without
  /// closing loses the marks made since the last save.
  ///
  /// The order is approximate, in one direction: a key's bit is chosen by a
  /// hash, so an object nobody read can share a bit with one that was read,
  /// and then it stays too until the bit ages out. An object whose mark lasts
  /// is never evicted early. All marks are lost when the number of objects in
  /// the bucket has grown or shrunk about four times, since the table then
  /// takes a new size. It is not a least-recently-used order: it does not
  /// say which of two read objects was read last, only that each was read in
  /// the last two turnovers.
  unreadFirst,
}

/// Lifecycle policy attached to a bucket.
///
/// Governs when stored items get evicted. Cellar runs a single background
/// timer per `Cellar` instance; on each tick it evaluates each bucket's
/// lifecycle and evicts items that violate the rules.
///
/// [maxBytes], [maxAge] and [clearOnOpen] run on every backend (local,
/// IndexedDB, custom) — the same evaluation logic. [enforceOnWrite] needs a
/// backend that reports its stored bytes. This is the load-bearing eviction
/// story; a system may also delete a bucket whose place lets the system free
/// space, and `Cellar.persistence()` reports what a bucket's place allows.
///
/// ## Common patterns — use the factory shortcuts
///
/// ```dart
/// Lifecycle.cache(maxBytes: 100 * 1024 * 1024)
/// Lifecycle.scratch()
/// ```
///
/// For custom rules, use the base constructor directly.
///
/// An object the system refuses to delete is skipped for that pass and
/// reported through `onEvictionError`; a newer object may go in its place,
/// since the size limit is the promise and the order is not.
final class Lifecycle {
  /// A policy with no [maxBytes], [maxAge], or [clearOnOpen] has no rules
  /// and never evicts by itself; `Cellar.shrinkTo` still works on its bucket.
  ///
  /// [enforceOnWrite] needs a [maxBytes]; [evictTo] needs one too and may not
  /// be above it or negative. `Cellar.open` throws [ArgumentError] for a
  /// policy that breaks these. Where asserts are on, this constructor fails
  /// first, and a `const` policy does not compile.
  const Lifecycle({
    this.maxBytes,
    this.maxAge,
    this.clearOnOpen = false,
    this.runInterval = const Duration(hours: 1),
    this.purgeable = false,
    this.canEvict,
    this.onEvicted,
    this.enforceOnWrite = false,
    this.evictTo,
    this.order = EvictionOrder.oldestFirst,
  }) : assert(
         !enforceOnWrite || maxBytes != null,
         'enforceOnWrite needs a maxBytes',
       ),
       assert(
         evictTo == null ||
             (maxBytes != null && evictTo >= 0 && evictTo <= maxBytes),
         'evictTo needs a maxBytes, and must lie between 0 and it',
       );

  /// Cache-style lifecycle. Bounded by [maxBytes] and/or [maxAge]; the bucket
  /// lives under `StorageRoots.purgeable` by default.
  ///
  /// ```dart
  /// Lifecycle.cache(maxBytes: 100 * 1024 * 1024)            // 100MB cap
  /// Lifecycle.cache(maxAge: Duration(days: 7))              // age cap
  /// Lifecycle.cache(maxBytes: 50 * 1024 * 1024, purgeable: false)  // in the persistent root
  /// Lifecycle.cache(maxBytes: 50 * 1024 * 1024, enforceOnWrite: true)  // kept as written
  /// Lifecycle.cache(maxBytes: 50 * 1024 * 1024, order: EvictionOrder.unreadFirst)  // keeps what is read
  /// ```
  const Lifecycle.cache({
    this.maxBytes,
    this.maxAge,
    this.runInterval = const Duration(hours: 1),
    this.purgeable = true,
    this.canEvict,
    this.onEvicted,
    this.enforceOnWrite = false,
    this.evictTo,
    this.order = EvictionOrder.oldestFirst,
  }) : clearOnOpen = false,
       assert(
         !enforceOnWrite || maxBytes != null,
         'enforceOnWrite needs a maxBytes',
       ),
       assert(
         evictTo == null ||
             (maxBytes != null && evictTo >= 0 && evictTo <= maxBytes),
         'evictTo needs a maxBytes, and must lie between 0 and it',
       );

  /// Scratch-style lifecycle. Clears the bucket every time `Cellar.open`
  /// runs. For what can be made again at any moment, since every open clears it,
  /// another instance's included (see [clearOnOpen]).
  const Lifecycle.scratch({this.purgeable = true})
    : maxBytes = null,
      maxAge = null,
      clearOnOpen = true,
      runInterval = const Duration(hours: 1),
      canEvict = null,
      onEvicted = null,
      enforceOnWrite = false,
      evictTo = null,
      order = EvictionOrder.oldestFirst;

  /// Total bytes cap, counted as the bucket stores them (an encrypted object
  /// counts its stored size, not the length a read returns). When exceeded,
  /// oldest items are evicted until the bucket holds at most [evictTo]. Null
  /// means no size cap.
  ///
  /// The size is the promise, and the order is by the best date cellar has. With
  /// a `trustedNow`, an object written after the device's clock was set back
  /// between two answers of that source can be taken for older than it is, until
  /// a pass dates it.
  ///
  /// A pass goes past an object it may not delete, one [canEvict] keeps or one
  /// the store refuses, and evicts newer ones in its place. After eight objects
  /// in a row that the store refused it stops, and the next pass goes on after
  /// them. What cannot be deleted still counts toward the size.
  ///
  /// Without [enforceOnWrite] the cap is met at the end of a pass: shortly
  /// after `Cellar.open`, on the timer, or when the application calls
  /// `Cellar.runLifecycle`, and a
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
  /// cap causes no listing; the bucket's small record is saved a few minutes
  /// later (see [order]). A write that takes it
  /// over starts a pass that does not block the write; any number of writes
  /// during a pass make one more pass. A pass that fails is reported through
  /// `Cellar.onEvictionError` with a null key, and the next write that grows
  /// the bucket asks again.
  ///
  /// With several instances on one store (tabs, processes), each instance
  /// holds its own view of the size, its last walk plus its own changes, within
  /// the cap. The bucket can pass the cap by what the others added since this
  /// instance's last walk, until the next pass: the timer's pass always walks
  /// and corrects it.
  ///
  /// When the objects that [canEvict] keeps alone exceed [maxBytes], every new
  /// object is evicted as soon as it is written, at the cost of one walk for
  /// each write; pin less than the cap.
  ///
  /// `Cellar.open` throws `CapabilityMissingError` when the bucket's backend does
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

  /// Which objects a pass that must free bytes evicts first. The default,
  /// [EvictionOrder.oldestFirst], takes the oldest written. With
  /// [EvictionOrder.unreadFirst] the objects the application read recently
  /// stay.
  ///
  /// The marks of that order, and the bucket's size as the runner last knew it,
  /// are saved in one small object of the bucket's own, under a name no caller
  /// can use: `list`, `listPage`, `storedBytes` and every size the cellar
  /// reports leave it out, and `Cellar.deletePrefix('')` deletes it like the
  /// rest. A bucket with [enforceOnWrite] saves the same record, so the next
  /// open knows the size before its first pass has counted the bucket. A bucket
  /// with [maxAge] saves it too, with the times the age rule needs. A bucket
  /// with [clearOnOpen] saves none. The record is a hint, saved at
  /// `Cellar.dispose`, a few minutes after a change, and by a pass that takes a
  /// new look at the clock: a process that dies
  /// without closing leaves the record of the last save, marks a few minutes
  /// old and a size that misses what was written since, and the first pass that
  /// walks the bucket corrects the size.
  final EvictionOrder order;

  /// Items older than this (by the object's age stamp, `ObjectInfo.agedFrom`;
  /// by `ObjectInfo.lastModified` for an object that has none) are evicted.
  /// Null means no age cap. With a `trustedNow`, `lastModified` is never used:
  /// a pass gives an object without a stamp the trusted time as its stamp (256
  /// objects a pass), and the object ages from there. On a backend that keeps
  /// no age stamps, such an object is then never evicted by age, and
  /// `Cellar.open` tells `onNotice` so.
  ///
  /// A `maxAge` rule is a deletion rule on a clock: the device's, or the
  /// `trustedNow` of a cellar that has one. Cellar keeps these promises about
  /// it:
  ///
  /// - It happens. An object past its `maxAge` is deleted by the second time
  ///   cellar looks at the clock after it became old: the first pass of the
  ///   next run (the pass shortly after `open`), or the timer pass one
  ///   `runInterval` after the last look while one run keeps going. This holds
  ///   on a phone, in a tab and in a short session alike.
  /// - One reading of the device's clock is never believed. A pass ages against
  ///   a time an earlier look saved, never against a reading it sees for the
  ///   first time. A first pass with no saved time deletes nothing by age. An
  ///   answer of a `trustedNow` is believed at once.
  /// - A clock set back deletes nothing extra. The clock is believed at once,
  ///   and objects age less, never more.
  /// - A clock put right undoes its claim. A saved time ahead of the clock is
  ///   replaced by the clock at once.
  /// - With a `trustedNow`, a write takes its age from the last answer plus the
  ///   time the device measured since. When the device's two clocks disagree
  ///   about that time, because it slept or its clock was set, the write is not
  ///   dated until the next pass that hears an answer, and ages from there. A
  ///   sleep and a clock set back by the same length, within five seconds, are
  ///   not seen.
  /// - Late is allowed, early is not. With a `trustedNow`, an object written
  ///   while the cellar had one is never deleted before its `maxAge` has passed
  ///   since the trusted time of its write, or since the answer of the first
  ///   pass that heard one and saw it without a stamp. A stamp written while the cellar had no `trustedNow` is
  ///   believed as it is.
  ///   Without one, an object is never deleted earlier than the device's own
  ///   dates say; a date written while the device's clock was wrong is
  ///   believed, since no device can tell it from a right one.
  ///
  /// An object dated later than every time a pass has believed gets the latest
  /// of those times as its stamp (256 objects a pass, on a backend that keeps
  /// age stamps), and ages from there.
  ///
  /// Not promised: that an object is deleted the moment it is old, and, without
  /// a `trustedNow`, protection from a clock that is wrong at a write or at a
  /// look. A clock that is wrong at two looks is believed, since no device can
  /// tell a wrong clock from days that passed. An application that must not
  /// lose data to a wrong clock gives cellar a `trustedNow`, or sets no
  /// `maxAge` on that bucket: `maxAge` is for what may be lost.
  final Duration? maxAge;

  /// Clear the bucket when `Cellar.open` runs. Useful for
  /// scratch / temp buckets that should never survive an app restart.
  ///
  /// A cellar with no `keyPrefix` clears the whole bucket, as
  /// `Cellar.clearBucket` does. A cellar with a `keyPrefix` clears the objects
  /// and the volumes under its prefix, and leaves those of every other cellar
  /// on the bucket.
  ///
  /// Every open clears it, whoever else has the store open: a second instance (a
  /// tab, a process) deletes what the first one wrote.
  final bool clearOnOpen;

  /// How often the lifecycle runner checks the bucket. Default: 1 hour.
  /// Multiple buckets share a single timer that fires at the shortest
  /// `runInterval` across configured buckets.
  final Duration runInterval;

  /// Whether the bucket's folder is under `StorageRoots.purgeable` (true) or
  /// under `StorageRoots.persistent` (false; `StorageRoots.noBackup`, when that
  /// root is given, for a bucket with `BucketConfig.excludeFromBackup`). A
  /// place where the system may free space may lose files one at a time when
  /// space runs low, so the caller asks for a bucket it can rebuild;
  /// `Cellar.persistence()` reports what the bucket's place allows, which may
  /// be `bestEffort` even without the flag. With `Cellar.withBackends`
  /// there are no roots to choose from.
  ///
  /// Cellar's lifecycle rules ([maxBytes], [maxAge], [clearOnOpen]) run on
  /// every backend regardless.
  final bool purgeable;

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
  /// throws, or has not answered after 3 seconds, keeps the object:
  /// `Cellar.onEvictionError` hears of it with the object's key, and the pass
  /// goes on. An object it keeps never ends a pass, however many there are: the
  /// pass goes past each and evicts newer ones.
  ///
  /// After eight calls in a row that have not answered in time the pass asks no
  /// more and keeps every object it would have asked about; the next pass asks
  /// again, from the object after those eight.
  final FutureOr<bool> Function(ObjectEntry entry)? canEvict;

  /// Called once for each object the runner deleted, after the delete, with
  /// the bucket's name and the key the caller wrote. A callback that throws
  /// is handed to the zone's uncaught-error handler, once; it does not stop
  /// the pass.
  final void Function(String bucket, ObjectEntry entry, EvictionReason reason)?
  onEvicted;

  /// True if any rule is configured. Used internally: a bucket with no rules
  /// needs no timer and gets no pass after open.
  @internal
  bool get hasRules => maxBytes != null || maxAge != null || clearOnOpen;
}
