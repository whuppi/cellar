import 'dart:async';

import 'package:cellar/src/backends/part_store/part_store.dart';
import 'package:cellar/src/backends/part_store/spec_checked_part_store.dart';
import 'package:cellar/src/backends/part_store/store/generation_holds.dart';
import 'package:cellar/src/backends/part_store/store/part_records.dart';
import 'package:cellar/src/backends/part_store/store/store_mark.dart';
import 'package:cellar/src/foundation/generation.dart';

/// The record prefix whose rest is a generation a later build keeps.
const String _keptPrefix = '.cellar/kept/';

final RegExp _generationToken = RegExp(r'^[0-9a-f]{32}$');

/// A generation with no record is removed only once its token is this old
/// when no holds are given: a write of another instance may still be filling it.
const Duration _youngAfter = Duration(hours: 24);

/// Removes the parts no record names.
final class PartSweep {
  /// Made once by the backend, after the parts it works with.
  PartSweep({
    required this._holds,
    required this._mark,
    required this._records,
    required this.checkNotDisposed,
    required this._store,
  });
  final GenerationHolds _holds;
  final StoreMark _mark;
  final PartRecords _records;

  /// Throws a [StateError] once the backend is disposed.
  final void Function() checkNotDisposed;
  final SpecCheckedPartStore _store;

  /// Runs one sweep; a call during it waits for the same one. [deletionNow] is
  /// the instant the sweep judges ages at, and is needed to remove an unnamed
  /// generation when the store has no holds.
  Future<void> run({DateTime? deletionNow}) {
    checkNotDisposed();
    final run = _sweep(deletionNow);
    late final Future<void> tracked;
    tracked = run.then((_) {}, onError: (Object _) {}).whenComplete(() {
      _holds.cleanups.remove(tracked);
    });
    _holds.cleanups.add(tracked);
    return run;
  }

  /// The generations the records name. A damaged record that still tells its
  /// generation counts; one that does not ends the sweep with its error, since
  /// any generation could be its own.
  Future<Set<String>> _namedGenerations() async {
    final named = <String>{};
    for (final key in await _records.listAllKeys('')) {
      final standing = await _records.standing(key);
      if (standing == null) continue;
      named.add(standing.generation ?? standing.whole.generation);
    }
    String? cursor;
    do {
      final page = await _store.listRecords(
        _keptPrefix,
        cursor: cursor,
        limit: 256,
      );
      for (final key in page.keys) {
        named.add(key.substring(_keptPrefix.length));
      }
      cursor = page.cursor;
    } while (cursor != null);
    return named;
  }

  /// Whether [generation] is old enough, by its token, to be removed with no
  /// holds: its write began more than [_youngAfter] before [deletionNow].
  bool _oldEnough(String generation, DateTime? deletionNow) {
    if (deletionNow == null || !_generationToken.hasMatch(generation)) {
      return false;
    }
    return generationBorn(generation)
        .isBefore(deletionNow.toUtc().subtract(_youngAfter));
  }

  /// Removes what no record names. A store this build may not change is left
  /// alone in silence, and with no holds so is a generation another instance
  /// may still be filling.
  Future<void> _sweep(DateTime? deletionNow) async {
    final leave = await _mark.mayChangeOrNull(create: false);
    if (leave == null) return;
    await removeUnnamed(
      leave,
      spare: (generation) =>
          _store.capabilities.holds == null &&
          !_oldEnough(generation, deletionNow),
    );
  }

  /// Removes the parts of generations no record names, except those that [spare]
  /// names and those a reader or a writer holds. The record set is read again
  /// after each candidate's exclusive hold is taken, so a writer that committed
  /// before releasing its hold is seen; a generation token is never reused, so
  /// no later commit can name it.
  Future<void> removeUnnamed(
    MayChange leave, {
    bool Function(String generation)? spare,
  }) async {
    final named = await _namedGenerations();
    final generations = <String>[];
    String? cursor;
    do {
      final page = await _store.listGenerations(cursor: cursor, limit: 256);
      generations.addAll(page.keys);
      cursor = page.cursor;
    } while (cursor != null);
    final held = <(String, PartHold)>[];
    try {
      for (final generation in generations) {
        if (_holds.closing) return;
        if (named.contains(generation)) continue;
        if (_holds.filling.contains(generation)) continue;
        if ((_holds.readers[generation] ?? 0) > 0) continue;
        if (spare?.call(generation) ?? false) continue;
        final hold = await _holds.tryHoldExclusive(generation);
        if (hold == null) continue;
        held.add((generation, hold));
      }
      if (held.isEmpty) return;
      final namedNow = await _namedGenerations();
      for (final (generation, _) in held) {
        if (_holds.closing) return;
        if (namedNow.contains(generation)) continue;
        if (_holds.filling.contains(generation)) continue;
        if ((_holds.readers[generation] ?? 0) > 0) continue;
        await _store.deleteParts(leave, generation);
      }
    } finally {
      for (final (_, hold) in held.reversed) {
        await hold.release();
      }
    }
  }
}
