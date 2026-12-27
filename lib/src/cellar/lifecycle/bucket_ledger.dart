import 'dart:async';
import 'dart:collection';

import 'package:cellar/src/cellar/lifecycle/eviction_marks.dart';
import 'package:cellar/src/cellar/lifecycle/lifecycle.dart';
import 'package:cellar/src/cellar/lifecycle/refusal_run.dart';
import 'package:cellar/src/cellar/lifecycle/walk_tracker.dart';
import 'package:cellar/src/cellar/storage_scope.dart';
import 'package:cellar/src/contract/capabilities/other_writers.dart';

/// What a run knows of one registered bucket: its bytes, marks, save timer and
/// the pass that works on it.
class BucketLedger {
  /// The ledger of the bucket [name], empty.
  BucketLedger(this.name, this.scope, this.lifecycle)
    : marks = lifecycle?.order == EvictionOrder.unreadFirst
          ? EvictionMarks()
          : null,
      keepsState =
          lifecycle != null &&
          !lifecycle.clearOnOpen &&
          (lifecycle.order == EvictionOrder.unreadFirst ||
              lifecycle.enforceOnWrite ||
              lifecycle.maxAge != null);

  /// The bucket's name.
  final String name;

  /// The bucket's scope.
  final StorageScope scope;

  /// Null for a bucket with no policy: the runner only counts it.
  final Lifecycle? lifecycle;

  /// The marks of a bucket with `EvictionOrder.unreadFirst`, else null.
  final EvictionMarks? marks;

  /// Whether the bucket saves a record: it has marks, `enforceOnWrite` or a
  /// `maxAge`, and does not clear on open.
  final bool keepsState;

  /// Whether the saved record was read (an absent one counts as read) since
  /// this run began. A bucket that keeps state saves nothing until it is.
  bool recordLoaded = false;

  /// The objects the last walk of the bucket met, or null before one (or from
  /// the loaded record).
  int? objects;

  /// Something in the record changed since the last save.
  bool dirty = false;

  /// A save is writing the record.
  bool saving = false;

  /// The armed save timer, and what is left of `LifecycleRunner.stateInterval`
  /// when it is armed in steps.
  Timer? stateTimer;

  /// What is left of the wait before the record is saved.
  Duration stateLeft = Duration.zero;

  /// The bucket's queue: one entry for each pass, count and save that runs or
  /// waits, in the order they were asked for. The first is the one that runs.
  /// An entry is in the queue from the moment it is asked for until its last
  /// call of the store has ended, and then completes, never with an error.
  final Queue<Completer<void>> jobs = Queue();

  /// A dispose has stopped waiting for a job of the bucket that is stuck: the
  /// last save, which waits behind it, writes nothing when its turn comes.
  bool abandoned = false;

  /// Whether a job of the bucket runs or waits.
  bool get busy => jobs.isNotEmpty;

  /// What the running job is doing now, for the error
  /// `LifecycleRunner.dispose` throws when the job does not stop.
  String step = 'starting';

  /// Set while one more pass is wanted after the running one.
  Completer<void>? extra;

  /// Whether a caller (not only writes) wants [extra]: it then runs whole.
  bool extraFromCaller = false;

  /// Whether the interval timer wants [extra]: its pass is then the timer's,
  /// and observes the clock as one.
  bool extraFromTimer = false;

  /// The time the last observation of the bucket saved: the device clock's
  /// reading, or a trusted answer (see [witnessed]). Null until a pass saves
  /// one; see `EvictionPass.run`.
  DateTime? lastPassAt;

  /// Whether [lastPassAt] is a trusted answer saved as witnessed, rather than
  /// the device clock's reading.
  bool witnessed = false;

  /// The highest time any pass has used as deletionNow without a trusted
  /// source, kept in the bucket's record; null until a pass without one.
  DateTime? believed;

  /// The stamp this run's passes age against: the saved stamp as it stood
  /// before this run's most recent observation. A reading an observation of
  /// this run takes is never what that run's own passes age against. Not
  /// saved: a run starts without one and its first pass sets it.
  DateTime? ageStamp;

  /// The clock's monotonic reading when this run last observed the bucket: its
  /// first pass, or a timer pass. Null until the run has observed it.
  Duration? stampedAt;

  /// Whether this run has observed the bucket. The passes of a run believe the
  /// stamp loaded from the record from this run's first observation on (see
  /// `EvictionPass.run`).
  bool observedThisRun = false;

  /// The clock's monotonic reading at the bucket's last sweep of leftovers
  /// that a use of it started, or at its registration.
  Duration sweptAt = Duration.zero;

  /// The sweep of the bucket's leftovers that runs now, or null.
  Future<void>? sweeping;

  /// The last age stamp a write of this bucket was given in this run, which
  /// the next stamp is later than. Not saved.
  DateTime? lastStamp;

  /// The saved record is of a higher version than this build's: the bucket
  /// runs without saved state, and saves none.
  bool newerRecord = false;

  /// The stored bytes of the bucket when they are known exactly, else null.
  int? known;

  /// The stored bytes of the bucket as far as the runner can tell; equal to
  /// [known] when that is set.
  int? estimate;

  /// Stops the listener of the scope's stored-bytes reports; null when the
  /// scope offers none.
  void Function()? stopListening;

  /// What the scope's backend knows of other instances on the store, or null.
  OtherWriters? writers;

  /// The backend's commit token at which [known] was proven. Another instance has
  /// written since when the backend's token is different now.
  int? commitToken;

  /// The walk of the running pass, while it reads pages.
  WalkTracker? walk;

  /// The keys the passes before this one failed on, when each of them stopped
  /// at a run of refusals (see `RefusalRun`); the next pass passes over them.
  /// Empty after a pass that ran to its end. Not saved.
  Set<String> _stuck = {};

  /// The keys a pass that evicts does not try from its start. They are kept for
  /// the pass after it only by [keepStuck], when that one stops too.
  Set<String> takeStuck() {
    final stuck = _stuck;
    _stuck = {};
    return stuck;
  }

  /// A pass stopped at a run of refusals, with [failed] not tried or failed on:
  /// the next one passes over them, unless they are more than a bucket
  /// remembers.
  void keepStuck(Set<String> failed) {
    if (failed.length <= RefusalRun.remembers) _stuck = failed;
  }

  /// The keys with a notice no report has closed yet, and their `before`.
  final Map<String, int> open = {};
}
