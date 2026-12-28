import 'dart:async';

import 'package:cellar/src/backends/part_store/part_store.dart';
import 'package:cellar/src/backends/part_store/spec_checked_part_store.dart';
import 'package:cellar/src/backends/part_store/store/part_records.dart';
import 'package:cellar/src/backends/part_store/store/store_mark.dart';
import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/foundation/generation.dart';
import 'package:cellar/src/foundation/key_queue.dart';
import 'package:cellar/src/rules/error_rekeying.dart';

/// What this instance does with one key now.
final class KeyState {
  /// The reads that hold a record of the key.
  int readers = 0;

  /// The writes that fill a generation of the key.
  int fills = 0;

  /// The generations to remove once no read holds them.
  final Set<String> owedRemovals = {};

  /// Whether a removal waits for the reads to end.
  bool cleanupOwed = false;

  /// Whether nothing of the key is left to remember.
  bool get isIdle => readers == 0 && fills == 0 && owedRemovals.isEmpty;
}

/// The hold of a generation in a store that offers none.
final class _NoHold implements PartHold {
  const _NoHold();

  @override
  Future<void> release() async {}
}

/// Who reads and who fills a generation, and the removal of one nobody holds.
final class GenerationHolds {
  /// Made once by the backend, after the parts it works with.
  GenerationHolds({
    required this._records,
    required this._store,
    required this._queue,
    required this._mark,
  });
  final PartRecords _records;
  final SpecCheckedPartStore _store;
  final KeyQueue _queue;
  final StoreMark _mark;

  /// What this instance does with each key now.
  final Map<String, KeyState> states = {};

  /// The removals that run beside the operations.
  final Set<Future<void>> cleanups = {};

  /// The generations this instance fills now.
  final Set<String> filling = {};

  /// How many reads of this instance hold each generation.
  final Map<String, int> readers = {};

  /// Whether the backend is being disposed: no new removal starts.
  bool closing = false;

  /// Holds [generation] alone, or answers null when another holds it.
  Future<PartHold?> tryHoldExclusive(String generation) async {
    final holds = _store.capabilities.holds;
    if (holds == null) return const _NoHold();
    return holds.tryHoldExclusive(generation);
  }

  Future<PartHold> _holdShared(String generation) async {
    final holds = _store.capabilities.holds;
    if (holds == null) return const _NoHold();
    return holds.holdShared(generation);
  }

  /// The record of a key with its generation held for a read.
  Future<({StoredPartRecord rec, Future<void> Function() release})> holdRecord(
    String key, {
    bool toWrite = false,
  }) async {
    final state = states.putIfAbsent(key, KeyState.new);
    for (var attempt = 0; attempt < 32; attempt++) {
      final PartRecord? stored;
      try {
        stored = await _store.readRecord(key);
      } on StorageError catch (error) {
        throw rekeyed(error, key);
      }
      if (stored == null) {
        _tidy(key);
        throw ObjectNotFoundError(key);
      }
      final rec = _records.parse(key, stored);
      state.readers++;
      readers[rec.generation] = (readers[rec.generation] ?? 0) + 1;
      final PartHold hold;
      try {
        hold = await _holdShared(rec.generation);
      } on Object catch (error, stack) {
        state.readers--;
        _leaveRead(rec.generation);
        _tidy(key);
        Error.throwWithStackTrace(error, stack);
      }
      var released = false;
      Future<void> release() async {
        if (released) return;
        released = true;
        await hold.release();
        state.readers--;
        _leaveRead(rec.generation);
        if (state.readers == 0 && state.owedRemovals.isNotEmpty) {
          _startCleanup(key);
        }
        _tidy(key);
      }

      final StoredPartRecord? again;
      try {
        final PartRecord? againStored = await _store.readRecord(key);
        again = againStored == null ? null : _records.parse(key, againStored);
      } on StorageError catch (error) {
        await release();
        throw rekeyed(error, key);
      } on Object catch (error, stack) {
        await release();
        Error.throwWithStackTrace(error, stack);
      }
      if (again != null && again.generation == rec.generation) {
        return (rec: again, release: release);
      }
      await release();
      if (again == null) throw ObjectNotFoundError(key);
    }
    _tidy(key);
    const cause = 'the object kept changing';
    throw toWrite
        ? WriteBusyError(key, cause: cause)
        : ReadError(key, cause: cause);
  }

  void _leaveRead(String generation) {
    final left = (readers[generation] ?? 0) - 1;
    if (left <= 0) {
      readers.remove(generation);
    } else {
      readers[generation] = left;
    }
  }

  void _tidy(String key) {
    final state = states[key];
    if (state != null && state.isIdle) states.remove(key);
  }

  void _startCleanup(String key) {
    if (closing) return;
    late final Future<void> task;
    task = _queue
        .run(key, () => _cleanupKey(key))
        .catchError((Object _) {})
        .whenComplete(() {
          cleanups.remove(task);
          _tidy(key);
        });
    cleanups.add(task);
  }

  Future<void> _cleanupKey(String key) async {
    final state = states[key];
    if (closing || state == null || state.readers > 0) return;
    final leave = await _mark.mayChangeOrNull(create: false);
    if (leave == null) return;
    final owed = Set<String>.of(state.owedRemovals);
    state.owedRemovals.clear();
    state.cleanupOwed = false;
    for (final generation in owed) {
      await _tryRemoveGeneration(generation, leave);
    }
  }

  /// Completes when no removal runs.
  Future<void> settled() async {
    while (cleanups.isNotEmpty) {
      await Future.wait(cleanups.toList());
    }
  }

  /// Removes the parts of [generation] when no reader and no filler holds it.
  Future<bool> _tryRemoveGeneration(String generation, MayChange leave) async {
    if (filling.contains(generation)) return false;
    if ((readers[generation] ?? 0) > 0) return false;
    final hold = await tryHoldExclusive(generation);
    if (hold == null) return false;
    try {
      if ((readers[generation] ?? 0) > 0 || filling.contains(generation)) {
        return false;
      }
      await _store.deleteParts(leave, generation);
      return true;
    } finally {
      await hold.release();
    }
  }

  /// Removes the parts of the generation [old] named after a change of [key]
  /// has committed. A record that [old] shares with another removes nothing,
  /// and neither does the generation [keep] that the change names. A reader of
  /// this instance, or an exclusive hold another instance keeps, leaves the
  /// parts to that reader's cleanup or the sweep. The parts of a damaged record
  /// (a null [old]) are left to the sweep, which reads what every record names:
  /// the damage may have taken the mark that another record shares them.
  Future<void> afterSwapRemove(
    MayChange leave,
    String key,
    StoredPartRecord? old, {
    String? keep,
  }) async {
    if (old == null || old.shared || old.generation == keep) return;
    final state = states[key];
    if (state != null && state.readers > 0) {
      state.owedRemovals.add(old.generation);
      state.cleanupOwed = true;
      return;
    }
    try {
      final removed = await _tryRemoveGeneration(old.generation, leave);
      if (!removed && state != null) {
        state.owedRemovals.add(old.generation);
        state.cleanupOwed = true;
        _startCleanup(key);
      }
    } on StorageError {
      final held = states.putIfAbsent(key, KeyState.new);
      held.owedRemovals.add(old.generation);
      held.cleanupOwed = true;
      _startCleanup(key);
    }
  }

  /// A new generation, held for the write that fills it.
  Future<({String token, Future<void> Function() release})> holdFill(
    String key,
  ) async {
    final state = states.putIfAbsent(key, KeyState.new);
    state.fills++;
    try {
      for (var draw = 0; draw < 8; draw++) {
        final token = newGeneration(
          PartRecords.generationTime(),
          random: PartRecords.random,
        );
        if (filling.contains(token)) continue;
        filling.add(token);
        final hold = await tryHoldExclusive(token);
        if (hold == null) {
          filling.remove(token);
          continue;
        }
        var released = false;
        return (
          token: token,
          release: () async {
            if (released) return;
            released = true;
            try {
              await hold.release();
            } finally {
              filling.remove(token);
              state.fills--;
              _tidy(key);
            }
          },
        );
      }
    } on Object catch (error, stack) {
      state.fills--;
      _tidy(key);
      Error.throwWithStackTrace(error, stack);
    }
    state.fills--;
    _tidy(key);
    throw WriteError(key, cause: 'no free generation');
  }
}
