import 'dart:typed_data';

import 'package:cellar/cellar_lowlevel.dart';

import 'faulty_backend.dart';
import 'in_memory_backend.dart';

/// A [FaultyBackend] that offers the chunked layer's [ChunkStoreBacking], and
/// records which calls the layer made to it.
class AtomicBackend extends FaultyBackend implements ChunkStoreBacking {
  AtomicBackend(InMemoryBackend super.inner);

  InMemoryBackend get _memory => inner as InMemoryBackend;

  @override
  late final BackendCapabilities capabilities = BackendCapabilities(
    databaseFiles: null,
    chunkStore: this,
    move: null,
    storedBytes: null,
    conditions: false,
  );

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
    ({List<String> puts, List<String> deletes, Map<String, DateTime> writtenAt})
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
    if (_failNextApply) {
      _failNextApply = false;
      throw WriteError(puts.keys.firstOrNull ?? '', cause: 'injected');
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
    ));
  }

  @override
  Future<void> changeMetadata(
    String key,
    ({String? contentType, Map<String, String> metadata}) Function(
      String? contentType,
      Map<String, String> metadata,
    )
    change,
  ) async {
    final hook = afterManifestHead;
    if (hook != null) {
      afterManifestHead = null;
      await hook();
    }
    final current = await inner.head(key);
    if (current == null) throw FileNotFoundError(key);
    final changed = change(current.contentType, current.metadata);
    await inner.updateMetadata(
      key,
      contentType: changed.contentType,
      metadata: changed.metadata,
    );
  }
}
