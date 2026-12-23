import 'dart:async';

import 'package:cellar/src/backends/part_store/spec_checked_part_store.dart';
import 'package:cellar/src/backends/part_store/store/generation_holds.dart';
import 'package:cellar/src/backends/part_store/store/part_records.dart';
import 'package:cellar/src/backends/part_store/store/store_mark.dart';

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

  // ── Sweep ───────────────────────────────────────────────────────────

  /// Runs one sweep; a call during it waits for the same one.
  Future<void> run() {
    checkNotDisposed();
    final run = _sweep();
    late final Future<void> tracked;
    tracked = run.then((_) {}, onError: (Object _) {}).whenComplete(() {
      _holds.cleanups.remove(tracked);
    });
    _holds.cleanups.add(tracked);
    return run;
  }

  Future<Set<String>> _namedGenerations() async {
    final named = <String>{};
    for (final key in await _records.listAllKeys('')) {
      final rec = await _records.read(key);
      if (rec != null) named.add(rec.generation);
    }
    return named;
  }

  /// Removes the parts of generations no record names. The record set is read
  /// again after each candidate's exclusive hold is taken, so a writer that
  /// committed before releasing its hold is seen; a generation token is never
  /// reused, so no later commit can name it.
  Future<void> _sweep() async {
    await _mark.check(create: false);
    final named = await _namedGenerations();
    final generations = <String>[];
    String? cursor;
    do {
      final page = await _store.listGenerations(cursor: cursor, limit: 256);
      generations.addAll(page.keys);
      cursor = page.cursor;
    } while (cursor != null);
    final held = <(String, Future<void> Function())>[];
    try {
      for (final generation in generations) {
        if (_holds.closing) return;
        if (named.contains(generation)) continue;
        if (_holds.filling.contains(generation)) continue;
        if ((_holds.readers[generation] ?? 0) > 0) continue;
        final letGo = await _holds.tryExclusive(generation);
        if (letGo == null) continue;
        held.add((generation, letGo));
      }
      if (held.isEmpty) return;
      final namedNow = await _namedGenerations();
      for (final (generation, _) in held) {
        if (_holds.closing) return;
        if (namedNow.contains(generation)) continue;
        if (_holds.filling.contains(generation)) continue;
        if ((_holds.readers[generation] ?? 0) > 0) continue;
        for (var index = 0; ; index++) {
          final part = await _store.readPart(generation, index);
          if (part == null) break;
          await _store.deletePart(generation, index);
        }
      }
    } finally {
      for (final (_, letGo) in held.reversed) {
        await letGo();
      }
    }
  }
}
