import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/src/cellar/lifecycle/bucket_ledger.dart';
import 'package:cellar/src/cellar/lifecycle/bucket_state.dart';
import 'package:cellar/src/cellar/lifecycle/lifecycle_failure.dart';
import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/foundation/callbacks.dart';

/// The saved record of each bucket: loaded once, saved a while after a change.
final class BucketRecords {
  /// Made once by the runner, after the parts it works with.
  BucketRecords({
    required this._stopped,
    required this.stateInterval,
    required this.timerStep,
    required this.onLifecycleError,
    required this._exclusive,
  });
  final Completer<void> _stopped;

  /// How long after a change a record is saved.
  final Duration stateInterval;

  /// The longest one timer waits.
  final Duration timerStep;

  /// Hears what a pass or a save could not do.
  final void Function(LifecycleFailure failure)? onLifecycleError;
  final Future<T> Function<T>(BucketLedger bucket, Future<T> Function() job)
  _exclusive;

  /// The bucket's record has something new to save: asks for the save timer
  /// when none is armed or running, and when the bucket keeps a record. A
  /// runner that is disposing keeps the change for its last save and arms
  /// nothing.
  void changed(BucketLedger bucket) {
    if (!bucket.keepsState) return;
    bucket.dirty = true;
    if (_stopped.isCompleted || bucket.stateTimer != null || bucket.saving) {
      return;
    }
    bucket.stateLeft = stateInterval;
    _armState(bucket);
  }

  void _armState(BucketLedger bucket) {
    final delay = bucket.stateLeft < timerStep ? bucket.stateLeft : timerStep;
    bucket.stateTimer = Timer(delay, () {
      bucket.stateTimer = null;
      if (_stopped.isCompleted) return;
      bucket.stateLeft -= delay;
      if (bucket.stateLeft > Duration.zero) {
        _armState(bucket);
        return;
      }
      save(bucket);
    });
  }

  /// Reads the saved record of [bucket] and applies it. A read that fails
  /// leaves the bucket unloaded: no save writes its record until a read has
  /// worked, and the next pass reads it again. An absent record is a loaded
  /// one, and so is a damaged one: no later read would answer it, and the next
  /// save replaces it.
  Future<void> load(BucketLedger bucket) async {
    try {
      final bytes = await bucket.scope.readState();
      if (bytes != null && BucketState.isNewer(bytes)) {
        bucket.newerRecord = true;
        bucket.recordLoaded = true;
        return;
      }
      final state = bytes == null ? null : BucketState.parse(bytes);
      if (state != null) {
        final marks = bucket.marks;
        if (marks != null && state.bits != 0) {
          marks.load(state.bits, state.current, state.previous);
          marks.turnBytes = state.turnBytes;
        }
        bucket.estimate = state.estimate;
        bucket.objects = state.objects;
        bucket.lastPassAt = state.lastPassAt;
        bucket.witnessed = state.witnessed;
        bucket.believed = state.believed;
      }
      bucket.recordLoaded = true;
    } catch (error, stack) {
      // A held store is the open's to end, not a failed read to report.
      if (error is StoreHeldError) Error.throwWithStackTrace(error, stack);
      bucket.recordLoaded = error is CorruptedObjectError;
      tell(
        () => onLifecycleError?.call(
          LifecycleFailure(
            bucket: bucket.name,
            error: error,
            stackTrace: stack,
          ),
        ),
      );
    }
  }

  /// Asks for a save of the bucket's record when it changed. Nobody waits for
  /// it. A runner that is disposing takes no new job: its [saveLast], which is
  /// behind every job of the bucket, saves the change.
  void save(BucketLedger bucket) {
    if (!bucket.dirty || _stopped.isCompleted) return;
    unawaited(_save(bucket));
  }

  /// The last job of the bucket's queue, for a runner that is disposing. It
  /// is always queued, whatever [BucketLedger.dirty] says now: a save that is
  /// writing has cleared that already, and one that fails sets it again. The
  /// job looks when its turn comes, with every earlier job ended.
  Future<void> saveLast(BucketLedger bucket) => _save(bucket);

  /// Saves the bucket's record as the bucket's own exclusive job, when it
  /// changed. A failure goes to [onLifecycleError] and leaves the record
  /// changed: the next change asks again. A record of a higher version is
  /// never written.
  Future<void> _save(BucketLedger bucket) async {
    try {
      await _exclusive(bucket, () async {
        if (!bucket.dirty || bucket.abandoned) return;
        bucket.step = 'saving the record';
        if (!bucket.recordLoaded) await load(bucket);
        if (bucket.newerRecord) {
          bucket.dirty = false;
          return;
        }
        // The load may have ended after the dispose gave the bucket up.
        if (bucket.abandoned) return;
        if (!bucket.recordLoaded || !bucket.dirty) return;
        bucket.saving = true;
        bucket.dirty = false;
        try {
          await bucket.scope.writeState(_stateOf(bucket).toBytes());
        } catch (error, stack) {
          bucket.dirty = true;
          Error.throwWithStackTrace(error, stack);
        } finally {
          bucket.saving = false;
        }
      });
    } catch (error, stack) {
      tell(
        () => onLifecycleError?.call(
          LifecycleFailure(
            bucket: bucket.name,
            error: error,
            stackTrace: stack,
          ),
        ),
      );
      return;
    }
    if (bucket.dirty) changed(bucket);
  }

  BucketState _stateOf(BucketLedger bucket) {
    final marks = bucket.marks;
    return BucketState(
      bits: marks?.bits ?? 0,
      current: marks?.currentBytes ?? Uint8List(0),
      previous: marks?.previousBytes ?? Uint8List(0),
      turnBytes: marks?.turnBytes ?? 0,
      estimate: bucket.estimate,
      objects: bucket.objects,
      lastPassAt: bucket.lastPassAt,
      witnessed: bucket.witnessed,
      believed: bucket.believed,
    );
  }
}
