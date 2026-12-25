import 'dart:async';
import 'dart:math';

import 'package:cellar/src/cellar/lifecycle/believed_time.dart';
import 'package:cellar/src/cellar/lifecycle/bucket_ledger.dart';
import 'package:cellar/src/cellar/lifecycle/bucket_records.dart';
import 'package:cellar/src/cellar/lifecycle/deletion_now.dart';
import 'package:cellar/src/cellar/lifecycle/eviction_callback.dart';
import 'package:cellar/src/cellar/lifecycle/eviction_candidates.dart';
import 'package:cellar/src/cellar/lifecycle/lifecycle.dart';
import 'package:cellar/src/cellar/lifecycle/walk_tracker.dart';
import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/contract/list_page.dart';
import 'package:cellar/src/contract/object_info.dart';
import 'package:cellar/src/foundation/callbacks.dart';
import 'package:cellar/src/foundation/clock.dart';
import 'package:meta/meta.dart';

/// Test hook: awaited by an eviction after it has read the object's head and
/// before it deletes on that etag. Null outside tests.
@visibleForTesting
Future<void> Function(String key)? debugBeforeEvictionDelete;

/// The heads read before `canEvict` was asked in one pass, by key. A delete
/// takes its head from here when there is one, so it is made on the etag the
/// question was asked about, and a head is taken once.
final class _HeadsSeen {
  final Map<String, ObjectInfo?> _heads = {};

  /// The head read for [key], or null when none was read; a read that found
  /// the object gone is a null head.
  ObjectInfo? remove(String key) => _heads.remove(key);

  void operator []=(String key, ObjectInfo? head) => _heads[key] = head;
}

/// What an eviction of one object did: a delete it made, an object already
/// gone, or an object kept (changed since it was judged, or refused).
enum _Outcome { deleted, gone, kept }

/// What one pass enforces: a stored-bytes limit with the reason its victims
/// carry, the size a pass that finds the bucket over the limit evicts down to
/// (the limit when [target] is null), and an age limit.
class EvictionRules {
  /// The rules of one pass. [target] is where a pass over the byte limit stops.
  EvictionRules(this.byteLimit, this.maxAge, this.byteReason, {int? target})
    : target = target ?? byteLimit;

  /// The most bytes the bucket may hold, or null.
  final int? byteLimit;

  /// The bytes a pass over the limit goes down to.
  final int? target;

  /// The oldest an object may get, or null.
  final Duration? maxAge;

  /// The reason told for an object that goes for its bytes.
  final EvictionReason byteReason;
}

/// One pass over a bucket: counts it, stamps ages, and evicts what the rules
/// say.
final class EvictionPass {
  /// Made once by the backend, after the parts it works with.
  EvictionPass({
    required this._records,
    required this._time,
    required this._trustedSource,
    required this._now,
    required this._clock,
    required this._stopped,
    required this.maxCandidates,
    required this.maxTouched,
    required this.onEvictionError,
    required this.onEvicted,
  });
  final BucketRecords _records;
  final BelievedTime _time;
  final Future<DateTime?> Function()? _trustedSource;
  final DateTime Function() _now;
  final Clock _clock;
  final Completer<void> _stopped;

  /// The most candidates a pass holds.
  final int maxCandidates;

  /// The most keys a walk follows by name.
  final int maxTouched;

  /// Hears what a pass or a save could not do.
  final EvictionErrorCallback? onEvictionError;

  /// Hears each eviction.
  final void Function(String bucket, ObjectEntry entry, EvictionReason reason)?
  onEvicted;

  /// The most entries any pass of this run held as candidates at once.
  int largest = 0;

  /// The rules the lifecycle of [bucket] gives.
  EvictionRules rulesOf(BucketLedger bucket) {
    final lifecycle = bucket.lifecycle;
    final maxBytes = lifecycle?.maxBytes;
    int? target;
    if (maxBytes != null) {
      final gap = lifecycle!.enforceOnWrite ? maxBytes ~/ 10 : 0;
      target = lifecycle.evictTo ?? maxBytes - gap;
    }
    return EvictionRules(
      maxBytes,
      lifecycle?.maxAge,
      EvictionReason.maxBytes,
      target: target,
    );
  }

  /// One pass. Answers the stored bytes the bucket held when the pass
  /// ended.
  ///
  /// Every loop is bounded: a walk ends when the backend's cursor does, and
  /// the pages of one walk are at most the bucket's objects; a walk repeats
  /// only after it deleted at least one object, or failed to delete one that
  /// the next walk then skips, so the walks are at most the objects the
  /// bucket held at the start plus one, when nothing else writes; the
  /// candidates evicted after a walk are at most [maxCandidates]. A walk that
  /// skipped marked objects and left the bucket over its target adds one more
  /// walk after turning the marks, at most twice in a pass: the second turn
  /// makes the rest of the pass ignore marks, so each pass has at most two
  /// walks of this kind and no walk that skips an object after them.
  ///
  /// Each walk settles the bucket's known total, when the backend reports (see
  /// `WalkTracker`): the reports that arrive while pages are read are folded in
  /// at the walk's end. The evictions after a walk are ordinary reports. One
  /// pass of [bucket].
  ///
  /// A `maxAge` rule counts each object's age from its `ObjectInfo.agedFrom`,
  /// the age stamp, never from `lastModified` while there is a trusted source.
  /// With a trusted source (`trustedNow`), the pass ages against the time
  /// `deletionNow` believes and never against the device's clock: an object
  /// with no stamp, or a stamp later than that time, is stamped with it and
  /// kept in that pass; a pass with no answer leaves such an object alone; an
  /// answer is saved in the record as witnessed. Without a trusted source a
  /// pass ages against the observation stamp: the time an earlier observation
  /// saved, never a reading seen for the first time, and with no stamp ages
  /// nothing; a stamp, or an unstamped object's store date, later than both
  /// the device's clock and the believed time is reset to the later of those
  /// two and kept in that pass; an object with no stamp ages by its store
  /// date. A stamp written at a pass is bounded per pass
  /// ([_ageStampsPerPass]). The device's clock is read only for the size
  /// order's ceiling.
  ///
  /// The pass is an observation when it is the first pass of this run, or a
  /// timer pass after a measured `runInterval` in this process (see
  /// `_observes`). An observation moves the stamp to the clock and saves it at
  /// once. So an object past `maxAge` is aged by the second run after it is
  /// old, and a clock set forward is believed only when a second observation
  /// of it saved it, never by one reading. A pass that fails by its own error
  /// still saves a stamp it moved. Without a trusted source the pass saves the
  /// highest time it has believed in the record (`believed`), which a write
  /// stamps its age from when that is later than the device's clock.
  Future<int> run(
    BucketLedger bucket,
    EvictionRules rules, {
    bool writesOnly = false,
    bool fromTimer = false,
  }) async {
    if (bucket.keepsState && !bucket.recordLoaded) await _records.load(bucket);
    final source = _trustedSource;
    if (source != null) {
      final deviceNow = _now().toUtc(); // clock-ok: size order, not age
      var moved = false;
      final believed = await _time.of(bucket);
      final heard = _time.heard;
      if (heard != null) {
        final time = heard.time.toUtc();
        if (bucket.lastPassAt != time || !bucket.witnessed) {
          bucket.lastPassAt = time;
          bucket.witnessed = true;
          moved = true;
        }
      }
      try {
        return await _passBody(
          bucket,
          rules,
          writesOnly: writesOnly,
          ageNow: believed,
          now: deviceNow,
          trusted: true,
        );
      } finally {
        if (moved) {
          _records.changed(bucket);
          unawaited(_records.save(bucket));
        }
      }
    }
    final answer = deletionNow(
      deviceNow: _now,
      clock: _clock,
      trustedNow: null,
      heard: null,
      saved: null,
      stop: _stopped.future,
      onAnswer: (_) {},
    );
    final now = (answer is Future<DateTime?> ? await answer : answer)!.toUtc();
    var moved = false;
    // The highest time any pass has used as deletionNow without a trusted
    // source, kept in the bucket's record: a write stamps its age from it
    // when it is later than the device's clock (B-1, B-2).
    final believed = bucket.believed;
    if (believed == null || now.isAfter(believed)) {
      bucket.believed = now;
      moved = true;
    }
    // A saved stamp ahead of the clock is refuted at once: the clock is the
    // time now, and the claim that stamp made does not count.
    final saved = bucket.lastPassAt;
    if (saved != null && now.isBefore(saved)) {
      bucket.lastPassAt = now;
      bucket.witnessed = false;
      moved = true;
    }
    final aging = bucket.ageStamp;
    if (aging != null && now.isBefore(aging)) bucket.ageStamp = now;
    if (_time.observes(bucket, fromTimer: fromTimer)) {
      // The observation ages this pass against the stamp saved before it, and
      // the passes after it against the same stamp: the reading it takes is
      // believed by the next observation, not by this run's own passes. It is
      // taken before the pass awaits, so a pass that starts meanwhile is not an
      // observation of its own.
      bucket.ageStamp = bucket.lastPassAt;
      bucket.lastPassAt = now;
      bucket.witnessed = false;
      bucket.stampedAt = _clock.monotonic();
      bucket.observedThisRun = true;
      moved = true;
    }
    // With no stamp the pass ages nothing: no earlier observation exists to
    // age against, and a single reading is never believed.
    try {
      return await _passBody(
        bucket,
        rules,
        writesOnly: writesOnly,
        ageNow: bucket.ageStamp,
        now: now,
        trusted: false,
      );
    } finally {
      _records.changed(bucket);
      if (moved) unawaited(_records.save(bucket));
    }
  }

  /// The most age stamps one pass writes. A store written before the stamp
  /// has one stamp per object to write at its first trusted pass; the rest
  /// wait for later passes, which costs only lateness: an object with no
  /// stamp is never aged.
  static const int _ageStampsPerPass = 256;

  /// How many deletes in a row may fail before a pass stops. A store where
  /// every delete is refused would otherwise be asked once per object, each a
  /// refusal of a second; after this many the pass stops, and the next pass
  /// starts again from the oldest object.
  static const int refusalsThatStopAPass = 8;

  /// The refusals in a row after one more call of [_evict]: an outcome that
  /// removed or found no object clears them, a failure adds one, and a kept
  /// object that did not fail leaves them.
  static int _nextRefusals(int refusals, _Outcome outcome, bool failed) =>
      outcome != _Outcome.kept ? 0 : (failed ? refusals + 1 : refusals);

  /// The later of [time] and [stamp], which is [time] when [stamp] is null.
  static DateTime _later(DateTime time, DateTime? stamp) =>
      stamp != null && stamp.isAfter(time) ? stamp : time;

  Future<int> _passBody(
    BucketLedger bucket,
    EvictionRules rules, {
    required bool writesOnly,
    required DateTime? ageNow,
    required DateTime now,
    required bool trusted,
  }) async {
    if (writesOnly) {
      // Only writes asked for this pass: when the bucket is within its limit
      // by the estimate, there is nothing to look for.
      final estimate = bucket.estimate;
      final limit = rules.byteLimit;
      if (estimate != null && limit != null && estimate <= limit) {
        return estimate;
      }
    }
    final failed = <String>{};
    var refusals = 0;
    final heads = _HeadsSeen();
    final maxAge = rules.maxAge;
    final cutoff = maxAge == null || ageNow == null
        ? null
        : ageNow.subtract(maxAge);
    // Stamps written at a pass are bounded per pass: an object with no stamp
    // is never aged, so the ones left for a later pass only wait.
    var stampsLeft = maxAge == null ? 0 : _ageStampsPerPass;
    final limit = rules.byteLimit;
    final target = rules.target;
    final reports = bucket.stopListening != null;
    var estimate = 0;
    var walked = false;
    var evicting = false;
    var turns = 0;
    var ignoreMarks = false;
    // The turnover of the bucket's marks, whatever pass evicts the bytes: its
    // own target (`Lifecycle.evictTo`, else `maxBytes` less the gap of
    // `enforceOnWrite`), or, with no `maxBytes`, the stored bytes it held when
    // this pass began: the estimate before the walk, else the walk's total.
    final bucketTarget = bucket.lifecycle?.maxBytes == null
        ? null
        : rulesOf(bucket).target;
    int? began = bucket.estimate;

    // The reports keep the bucket's own numbers current beside the pass; the
    // local count follows only what this pass deletes.
    int current() =>
        bucket.known ?? (reports ? bucket.estimate : null) ?? estimate;

    while (true) {
      if (_stopped.isCompleted) return current();
      // What the pass must still free to reach its target, when the size is
      // known before the walk: never less than one byte, so a stale estimate
      // still leaves the oldest object to evict and the next walk corrects it.
      final basis = reports ? bucket.estimate : (walked ? estimate : null);
      final need = basis == null || target == null
          ? null
          : max(1, basis - target);
      final candidates = limit == null
          ? null
          : EvictionCandidates(
              maxCandidates,
              need: need,
              ceiling: _later(now, bucket.lastStamp),
              stampCeiling: trusted
                  ? _later(ageNow ?? now, bucket.lastStamp)
                  : null,
            );
      final failedBefore = failed.length;
      final marks = ignoreMarks ? null : bucket.marks;
      var skipped = false;
      var seen = 0;
      var removed = false;
      // What other instances have committed so far, and every commit of
      // theirs that was counted is visible to the pages below.
      final writers = bucket.writers;
      final markBefore = writers == null ? null : await writers.mark();
      await writers?.settle();
      if (_stopped.isCompleted) return current();
      // A commit whose notice came before the walk may show its change to a
      // page of the walk before it reports: its key is followed from the start.
      final walk = WalkTracker(maxTouched)..follow(bucket.open);
      bucket.walk = walk;
      try {
        bucket.step = 'listing the walk';
        // With information, so the walk carries each object's age stamp: the
        // age rule counts from it and size order ranks by it where it exists.
        await for (final entry in bucket.scope.walk('', withInfo: true)) {
          if (_stopped.isCompleted) return current();
          walk.met(entry);
          seen++;
          if (failed.contains(entry.key)) continue;
          var judged = entry;
          var aged = false;
          if (maxAge != null) {
            final info = entry.info;
            final stamp = info?.agedFrom;
            if (trusted) {
              final trustedNow = ageNow;
              if (trustedNow != null) {
                if (info != null &&
                    (stamp == null || stamp.isAfter(trustedNow))) {
                  // A-2 and C-1: no stamp, or a stamp later than the trusted
                  // time, is stamped with that time and kept in this pass.
                  if (stampsLeft > 0 && info.etag != null) {
                    stampsLeft--;
                    final stamped = await _stamp(bucket, entry, trustedNow);
                    if (stamped != null) judged = stamped;
                  }
                } else if (stamp != null &&
                    cutoff != null &&
                    stamp.isBefore(cutoff)) {
                  aged = true;
                }
              }
              // A-3: no answer leaves every object alone; A-4: the store's
              // lastModified is never read for age.
            } else {
              // Without a source: C-2 resets a stamp, or a store date with no
              // stamp, later than both the device's clock and the believed
              // time; B-3 ages an object with no stamp by its store date.
              final floor = _later(bucket.believed!, bucket.lastStamp);
              final seenAt = stamp ?? entry.lastModified;
              if (seenAt.isAfter(floor)) {
                if (stampsLeft > 0 && info != null && info.etag != null) {
                  stampsLeft--;
                  final reset = await _stamp(bucket, entry, floor);
                  if (reset != null) judged = reset;
                }
              } else if (cutoff != null && seenAt.isBefore(cutoff)) {
                aged = true;
              }
            }
          }
          if (aged) {
            if (!await _mayEvict(
              bucket,
              judged,
              heads,
              cutoff: cutoff,
              trusted: trusted,
            )) {
              continue;
            }
            final outcome = await _evict(
              bucket,
              judged,
              EvictionReason.maxAge,
              failed,
              heads: heads,
              cutoff: cutoff,
              trusted: trusted,
              walk: reports ? walk : null,
            );
            refusals = _nextRefusals(
              refusals,
              outcome,
              failed.contains(judged.key),
            );
            if (refusals == refusalsThatStopAPass) return current();
            if (outcome != _Outcome.kept) {
              // With reports the delete's own report takes it off the sum.
              if (!reports) walk.sum -= judged.storedBytes;
              removed = true;
            }
          } else if (candidates != null) {
            if (marks != null && marks.isMarked(entry.key)) {
              // Read lately: not offered, and `canEvict` is not asked.
              skipped = true;
            } else if (candidates.wouldTake(judged) &&
                await _mayEvict(bucket, judged, heads, trusted: trusted)) {
              candidates.add(judged);
            }
          }
        }
        // Reports that arrive during this await still reach the walk.
        final markAfter = writers == null ? null : await writers.mark();
        // No await from here to the end of the block: no report can arrive
        // between.
        estimate = walk.total;
        walked = true;
        began ??= estimate;
        if (reports) {
          final alone = markBefore == markAfter;
          if (walk.isExact && alone) {
            bucket.known = estimate;
            bucket.mark = markBefore;
          } else if (!alone) {
            // An instance that is not this one wrote beside the walk.
            bucket.known = null;
          }
          // A walk that saw a report without an amount may have counted what
          // is gone; any other inexact walk is off by one deleted key at most.
          final before = bucket.estimate;
          bucket.estimate =
              bucket.known ?? (walk.unknownSeen ? null : estimate);
          if (bucket.estimate != before) _records.changed(bucket);
        }
        _walked(bucket, seen);
        largest = max(largest, candidates?.largestHeld ?? 0);
      } finally {
        bucket.walk = null;
      }
      candidates?.finish();

      if (limit == null || target == null) return current();
      if (current() > limit) evicting = true;
      if (!evicting) return current();
      while (current() > target && candidates!.isNotEmpty) {
        if (_stopped.isCompleted) return current();
        final victim = candidates.takeOldest();
        final outcome = await _evict(
          bucket,
          victim,
          rules.byteReason,
          failed,
          heads: heads,
          cutoff: null,
          trusted: trusted,
        );
        refusals = _nextRefusals(
          refusals,
          outcome,
          failed.contains(victim.key),
        );
        if (refusals == refusalsThatStopAPass) return current();
        if (outcome != _Outcome.kept) {
          estimate -= victim.storedBytes;
          removed = true;
          _evictedForSize(
            bucket,
            victim.storedBytes,
            max(1, bucketTarget ?? began),
          );
        }
      }
      if (current() <= target) return current();
      // Every candidate has been tried and the bucket is still over its
      // target, with objects held back by their marks: age the marks, and
      // walk again. After the second turn nothing from before the pass is
      // marked, and the rest of the pass ignores marks, so a mark never holds
      // the bucket over its limit.
      if (skipped && turns < 2) {
        turns++;
        if (turns == 2) ignoreMarks = true;
        marks!.turn();
        _records.changed(bucket);
        continue;
      }
      // The walk held every candidate it needed, and what is above the target
      // now was written while the pass ran: a pass does not chase a writer
      // once the bucket is within its limit.
      if (current() <= limit && !candidates!.leftOutByCapacity) {
        return current();
      }
      // A walk that left no candidate out and skipped no marked object
      // offered every object that may be evicted, and each has been tried:
      // another walk finds nothing. (A walk that skipped marked objects
      // turned the marks above and never reaches here, unless the marks are
      // ignored already.)
      if (!candidates!.leftOutByCapacity && !candidates.leftOutByNeed) {
        return current();
      }
      // Candidates that were left out because older ones seemed enough may
      // be needed when those could not be deleted: a failure is skipped from
      // now on, so each such walk moves the pass on.
      final blocked = candidates.leftOutByNeed && failed.length > failedBefore;
      if (!removed && !blocked) return current();
    }
  }

  /// A walk of [bucket] met [objects] objects: the marks take their size from
  /// the count, and the record keeps the count.
  void _walked(BucketLedger bucket, int objects) {
    if (bucket.objects != objects) {
      bucket.objects = objects;
      _records.changed(bucket);
    }
    if (bucket.marks?.resizeFor(objects) ?? false) _records.changed(bucket);
  }

  /// A pass evicted [bytes] stored bytes of [bucket] for size: when that makes
  /// the bytes evicted since the last turn reach [turnAt], the marks turn.
  void _evictedForSize(BucketLedger bucket, int bytes, int turnAt) {
    final marks = bucket.marks;
    if (marks == null) return;
    marks.turnBytes += bytes;
    if (marks.turnBytes >= turnAt) marks.turn();
    _records.changed(bucket);
  }

  /// Asks `canEvict` about [entry]. When it is asked, the object's head is read
  /// first and kept in [heads]: the eviction deletes on the etag that head
  /// carries, so an object rewritten after the question is never evicted. With
  /// no `canEvict` nothing is read here; the eviction reads the head itself.
  Future<bool> _mayEvict(
    BucketLedger bucket,
    ObjectEntry entry,
    _HeadsSeen heads, {
    DateTime? cutoff,
    required bool trusted,
  }) async {
    final canEvict = bucket.lifecycle?.canEvict;
    if (canEvict == null) return true;
    bucket.step = 'asking canEvict about ${entry.key}';
    final head = await _headNow(bucket, entry);
    heads[entry.key] = head;
    if (head == null) return true;
    if (!_stillMeets(entry, head, cutoff, trusted: trusted)) return false;
    return ask(
      () => canEvict(_entryOf(head)),
      bound: trustedNowWait,
      safe: false,
      report: (error) =>
          tell(() => onEvictionError?.call(bucket.name, entry.key, error)),
    );
  }

  /// The object now, as one head answers it; null when it is gone.
  Future<ObjectInfo?> _headNow(BucketLedger bucket, ObjectEntry entry) =>
      bucket.scope.head(entry.key);

  /// The listing entry of the version [head] describes: every field is that
  /// version's, so `canEvict` judges the object the delete will name.
  ObjectEntry _entryOf(ObjectInfo head) => ObjectEntry(
    key: head.key,
    storedBytes: head.storedBytes,
    lastModified: head.lastModified,
    info: head,
  );

  /// Whether [head], the object now, still meets the rule [entry] was picked
  /// by. The rule judged the time the walk listed: a time that moved is a fact
  /// the rule never saw, so the object is not the one that was picked. An equal
  /// time is the same candidate, and the rule's answer stands. An age rule
  /// also needs the object still older than [cutoff]: by its age stamp when
  /// there is a trusted source, and by its stamp or its store date otherwise.
  bool _stillMeets(
    ObjectEntry entry,
    ObjectInfo head,
    DateTime? cutoff, {
    required bool trusted,
  }) {
    if (head.lastModified != entry.lastModified) return false;
    if (cutoff == null) return true;
    final stamp = head.agedFrom;
    if (trusted) return stamp != null && stamp.isBefore(cutoff);
    return (stamp ?? head.lastModified).isBefore(cutoff);
  }

  /// Writes [agedFrom] on [entry]'s object at a pass, conditional on the etag
  /// the walk read. Answers the entry with its new stamp, or null when the
  /// backend keeps no stamps, the object's information cannot be read, or
  /// another change of the key landed since the walk (its new version is
  /// judged by the next pass). A failure is reported and taken as null.
  Future<ObjectEntry?> _stamp(
    BucketLedger bucket,
    ObjectEntry entry,
    DateTime agedFrom,
  ) async {
    final info = entry.info;
    final etag = info?.etag;
    final stamper = bucket.scope.ageStamps;
    if (info == null || etag == null || stamper == null) return null;
    try {
      await stamper.stamp(
        bucket.scope.backendKey(entry.key),
        agedFrom: agedFrom,
        ifMatch: etag,
      );
    } on PreconditionFailedError {
      return null;
    } catch (error) {
      tell(() => onEvictionError?.call(bucket.name, entry.key, error));
      return null;
    }
    return ObjectEntry(
      key: entry.key,
      storedBytes: entry.storedBytes,
      lastModified: entry.lastModified,
      info: info.copyWith(agedFrom: agedFrom),
    );
  }

  /// Deletes [entry] unless it changed since the walk saw it. Answers what
  /// happened: `deleted` when this pass deleted it, `gone` when it was no
  /// longer in the bucket, and `kept` otherwise. An `IncompatibleStoreError`
  /// ends the pass, for the caller to report.
  Future<_Outcome> _evict(
    BucketLedger bucket,
    ObjectEntry entry,
    EvictionReason reason,
    Set<String> failed, {
    required _HeadsSeen heads,
    required DateTime? cutoff,
    required bool trusted,
    WalkTracker? walk,
  }) async {
    // Inside a walk the reports of this head and delete are the walk's own:
    // they settle the entry the walk already counted.
    walk?.holdOwn(entry);
    try {
      bucket.step = 'evicting ${entry.key}';
      if (_stopped.isCompleted) return _Outcome.kept;
      // The head `canEvict` saw, or the head read now. A missing object is no
      // longer in the bucket.
      final current = heads.remove(entry.key) ?? await _headNow(bucket, entry);
      if (current == null) return _Outcome.gone;
      if (!_stillMeets(entry, current, cutoff, trusted: trusted)) {
        return _Outcome.kept;
      }
      if (_stopped.isCompleted) return _Outcome.kept;
      await debugBeforeEvictionDelete?.call(entry.key);
      // The delete is made on that head's etag, so a write since the head is
      // refused by the condition: that is "changed". A backend without
      // conditions has no etag and takes the delete unconditionally.
      try {
        await bucket.scope.delete(entry.key, ifMatch: current.etag);
      } on PreconditionFailedError {
        return _Outcome.kept;
      }
    } on IncompatibleStoreError catch (error, stack) {
      Error.throwWithStackTrace(error, stack);
    } catch (e) {
      failed.add(entry.key);
      tell(() => onEvictionError?.call(bucket.name, entry.key, e));
      return _Outcome.kept;
    } finally {
      walk?.releaseOwn();
    }
    tell(() => onEvicted?.call(bucket.name, entry, reason));
    tell(() => bucket.lifecycle?.onEvicted?.call(bucket.name, entry, reason));
    return _Outcome.deleted;
  }
}
