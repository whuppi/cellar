import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/cellar_lowlevel.dart';

import 'faulty_backend.dart';
import 'hold.dart';
import 'in_memory_backend.dart';

/// A [FaultyBackend] that offers the chunked layer's [ChunkStore], and
/// records which calls the layer made to it.
///
/// A step ([applyAtomically], [changeMetadata]) runs alone: no other step of
/// this backend, from any layer sharing it, runs between its checks and its
/// changes. It answers conditions as the store under it does, and that store
/// must give a chunk store etags.
class AtomicBackend extends FaultyBackend implements ChunkStore {
  AtomicBackend(InMemoryBackend super.inner);

  InMemoryBackend get _memory => inner as InMemoryBackend;

  @override
  late final BackendCapabilities capabilities = BackendCapabilities(
    volumes: null,
    chunkStore: this,
    mover: null,
    storedBytes: null,
    conditions: _memory.conditions,
    otherWriters: null,
    verifier: null,
    materializer: this,
    persistence: null,
  );

  Future<void> _stepsEnd = Future<void>.value();

  Future<T> _alone<T>(Future<T> Function() step) async {
    final previous = _stepsEnd;
    final done = Completer<void>();
    _stepsEnd = done.future;
    await previous;
    try {
      return await step();
    } finally {
      done.complete();
    }
  }

  /// Whether every step that carries `unchanged` fails it, as a store that
  /// another writer keeps changing does.
  bool failEveryCheck = false;

  /// How many steps failed their check because of [failEveryCheck].
  int failedChecks = 0;

  Hold? _applyHold;

  /// Holds the next [applyAtomically] open before it checks or changes
  /// anything: `reached` completes when the call has arrived, and the step
  /// goes on when `release` is called.
  Hold holdNextApply() => _applyHold = Hold();

  /// The calls to [write], in order, by record key.
  final List<String> writes = [];

  /// The calls to [delete], in order, by record key.
  final List<String> deleted = [];

  /// The calls to [head], in order, by record key.
  final List<String> heads = [];

  /// The calls to [list], in order, by prefix.
  final List<String> lists = [];

  /// The record keys of every [applyAtomically] call that applied.
  final List<
    ({
      List<String> puts,
      List<String> deletes,
      Map<String, DateTime> writtenAt,
      Map<String, String?> unchanged,
    })
  >
  applied = [];

  /// The prefixes [listKeys] was called with.
  final List<String> listedKeys = [];

  bool _failNextApply = false;

  /// Makes the next [applyAtomically] throw before it changes anything.
  void failNextApply() => _failNextApply = true;

  @override
  Future<void> write(
    String key,
    Uint8List bytes, [
    WriteOptions options = const WriteOptions(),
  ]) {
    writes.add(key);
    return super.write(key, bytes, options);
  }

  @override
  Future<void> delete(String key, {String? ifMatch}) {
    deleted.add(key);
    return super.delete(key, ifMatch: ifMatch);
  }

  @override
  Future<ObjectInfo?> head(String key) {
    heads.add(key);
    return super.head(key);
  }

  @override
  Future<List<ObjectInfo>> list(String prefix) {
    lists.add(prefix);
    return super.list(prefix);
  }

  @override
  Future<List<String>> listKeys(
    String prefix, {
    String? after,
    int? limit,
  }) async {
    if (limit != null && limit < 1) {
      throw ArgumentError.value(limit, 'limit', 'must be at least 1');
    }
    listedKeys.add(prefix);
    final keys = [
      for (final info in await inner.list(prefix))
        if (after == null || info.key.compareTo(after) > 0) info.key,
    ]..sort();
    return limit == null ? keys : keys.take(limit).toList();
  }

  @override
  Future<void> applyAtomically({
    required Map<String, ({Uint8List bytes, WriteOptions options})> puts,
    required List<String> deletes,
    List<String> absent = const [],
    String? noManifestUnder,
    String? unlessExists,
    Map<String, DateTime> writtenAt = const {},
    Map<String, String?> unchanged = const {},
    List<String> present = const [],
  }) async {
    for (final key in writtenAt.keys) {
      if (!puts.containsKey(key)) {
        throw ArgumentError.value(
          key,
          'writtenAt',
          'a time can only be given to a record among the puts',
        );
      }
    }
    final hold = _applyHold;
    if (hold != null) {
      _applyHold = null;
      await hold.arrive();
    }
    await _alone(
      () => _apply(
        puts: puts,
        deletes: deletes,
        absent: absent,
        noManifestUnder: noManifestUnder,
        unlessExists: unlessExists,
        writtenAt: writtenAt,
        unchanged: unchanged,
        present: present,
      ),
    );
  }

  Future<void> _apply({
    required Map<String, ({Uint8List bytes, WriteOptions options})> puts,
    required List<String> deletes,
    required List<String> absent,
    required String? noManifestUnder,
    required String? unlessExists,
    required Map<String, DateTime> writtenAt,
    required Map<String, String?> unchanged,
    required List<String> present,
  }) async {
    if (_failNextApply) {
      _failNextApply = false;
      throw WriteError(puts.keys.firstOrNull ?? '', cause: 'injected');
    }
    if (failEveryCheck && unchanged.isNotEmpty) {
      failedChecks++;
      throw PreconditionFailedError(
        unchanged.keys.first,
        expected: unchanged.values.first,
        actual: 'changed-by-another',
      );
    }
    for (final MapEntry(:key, value: expected) in unchanged.entries) {
      final actual = (await inner.head(key))?.etag;
      if (actual != expected) {
        throw PreconditionFailedError(key, expected: expected, actual: actual);
      }
    }
    for (final record in present) {
      if (!await inner.exists(record)) throw ObjectNotFoundError(record);
    }
    const suffix = ChunkedBackend.manifestSuffix;
    final errorKey = puts.keys.firstOrNull ?? '';
    final waived = unlessExists != null && await inner.exists(unlessExists);
    for (final record in absent) {
      if (!waived && await inner.exists(record)) {
        throw KeyConflictError(
          errorKey,
          conflictsWith: record.substring(0, record.length - suffix.length),
        );
      }
    }
    if (noManifestUnder != null && !waived) {
      final under = [
        for (final info in await inner.list(noManifestUnder))
          if (info.key.endsWith(suffix)) info.key,
      ]..sort();
      if (under.isNotEmpty) {
        throw KeyConflictError(
          errorKey,
          conflictsWith: under.first.substring(
            0,
            under.first.length - suffix.length,
          ),
        );
      }
    }
    for (final entry in puts.entries) {
      await inner.write(entry.key, entry.value.bytes, entry.value.options);
      final time = writtenAt[entry.key];
      if (time != null) _memory.setLastModified(entry.key, time);
    }
    for (final key in deletes) {
      await inner.delete(key);
    }
    applied.add((
      puts: puts.keys.toList(),
      deletes: List.of(deletes),
      writtenAt: Map.of(writtenAt),
      unchanged: Map.of(unchanged),
    ));
  }

  @override
  Future<void> changeMetadata(
    String key,
    ({String? contentType, Map<String, String> metadata}) Function(
      String? contentType,
      Map<String, String> metadata,
    )
    change, {
    String? ifMatch,
  }) async {
    final hook = afterManifestHead;
    if (hook != null) {
      afterManifestHead = null;
      await hook();
    }
    await _alone(() async {
      final current = await inner.head(key);
      if (current == null) {
        throw ifMatch == null
            ? ObjectNotFoundError(key)
            : PreconditionFailedError(key, expected: ifMatch);
      }
      if (ifMatch != null && current.etag != ifMatch) {
        throw PreconditionFailedError(
          key,
          expected: ifMatch,
          actual: current.etag,
        );
      }
      final changed = change(current.contentType, current.metadata);
      await inner.replaceMetadata(
        key,
        contentType: changed.contentType,
        metadata: changed.metadata,
      );
    });
  }
}
