import 'dart:async';

import 'package:cellar/src/cellar/lifecycle/bucket_ledger.dart';
import 'package:cellar/src/cellar/lifecycle/eviction.dart';
import 'package:cellar/src/cellar/lifecycle/heads_seen.dart';
import 'package:cellar/src/cellar/lifecycle/lifecycle.dart';
import 'package:cellar/src/cellar/lifecycle/lifecycle_failure.dart';
import 'package:cellar/src/cellar/lifecycle/unanswered_run.dart';
import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/contract/list_page.dart';
import 'package:cellar/src/contract/object_info.dart';
import 'package:cellar/src/foundation/callbacks.dart';

/// How long a pass waits for one answer of `Lifecycle.canEvict` before it keeps
/// the object and goes on.
const Duration canEvictWait = Duration(seconds: 3);

/// Says of one object whether a pass may evict it, from the object as it is
/// now, never from its listing entry alone.
final class EvictionJudge {
  /// Reports what it could not read to [onLifecycleError].
  EvictionJudge(this.onLifecycleError);

  /// Hears what a pass could not do.
  final void Function(LifecycleFailure failure)? onLifecycleError;

  /// Asks `canEvict` about [entry], which goes for [reason]. When it is asked,
  /// the object's head is read first and kept in [heads]: the eviction deletes
  /// on the etag that head carries, so an object rewritten after the question
  /// is never evicted. With no `canEvict` nothing is read here; the eviction
  /// reads the head itself. An object whose head cannot be read is reported,
  /// kept and added to [failed]. Once [questions] says that the callback does
  /// not answer, it is not asked and the object is kept; the objects of that
  /// run join [failed], which the next pass of [bucket] passes over.
  Future<bool> mayEvict(
    BucketLedger bucket,
    ObjectEntry entry,
    HeadsSeen heads,
    Set<String> failed,
    UnansweredRun questions, {
    required EvictionReason reason,
    DateTime? cutoff,
    required bool trusted,
  }) async {
    final canEvict = bucket.lifecycle?.canEvict;
    if (canEvict == null) return true;
    if (questions.stopped) return false;
    bucket.step = 'asking canEvict about ${entry.key}';
    ObjectInfo? read;
    try {
      read = await headNow(bucket, entry);
    } on IncompatibleStoreError catch (error, stack) {
      Error.throwWithStackTrace(error, stack);
    } catch (error, stack) {
      keepFailed(bucket, entry, error, stack, failed);
      return false;
    }
    final head = read;
    heads[entry.key] = head;
    if (head == null) return true;
    if (!stillMeets(entry, head, cutoff, trusted: trusted)) return false;
    // A throw came back in time, whatever it threw: it is no answer, and it
    // cost the pass no wait.
    var cameBack = false;
    var threw = false;
    final may = await ask(
      () async {
        try {
          return await canEvict(
            Eviction(bucket: bucket.name, entry: entryOf(head), reason: reason),
          );
        } catch (error, stack) {
          threw = true;
          Error.throwWithStackTrace(error, stack);
        } finally {
          cameBack = true;
        }
      },
      bound: canEvictWait,
      safe: false,
      report: (error, stack) => tell(
        () => onLifecycleError?.call(
          LifecycleFailure(
            bucket: bucket.name,
            key: entry.key,
            error: error,
            stackTrace: stack,
          ),
        ),
      ),
    );
    if (!cameBack) {
      questions.unanswered(entry.key);
      if (questions.stopped) {
        bucket.keepStuck(failed..addAll(questions.keys));
      }
    } else if (!threw) {
      questions.answered();
    }
    return may;
  }

  /// Whether the object of [entry], which a listing gave no information for,
  /// can be read now. One that cannot is reported and added to [failed], so
  /// the pass names it once; one that is gone is not there to judge.
  Future<bool> canRead(
    BucketLedger bucket,
    ObjectEntry entry,
    Set<String> failed,
  ) async {
    bucket.step = 'reading ${entry.key} again';
    try {
      return await headNow(bucket, entry) != null;
    } catch (error, stack) {
      keepFailed(bucket, entry, error, stack, failed);
      return false;
    }
  }

  /// Reports that [entry] could not be judged or deleted for [error], and keeps
  /// it out of the rest of the pass through [failed].
  void keepFailed(
    BucketLedger bucket,
    ObjectEntry entry,
    Object error,
    StackTrace stack,
    Set<String> failed,
  ) {
    failed.add(entry.key);
    tell(
      () => onLifecycleError?.call(
        LifecycleFailure(
          bucket: bucket.name,
          key: entry.key,
          error: error,
          stackTrace: stack,
        ),
      ),
    );
  }

  /// The object now, as one head answers it; null when it is gone.
  Future<ObjectInfo?> headNow(BucketLedger bucket, ObjectEntry entry) =>
      bucket.scope.head(entry.key);

  /// The listing entry of the version [head] describes: every field is that
  /// version's, so `canEvict` judges the object the delete will name.
  ObjectEntry entryOf(ObjectInfo head) => ObjectEntry(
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
  bool stillMeets(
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
}
