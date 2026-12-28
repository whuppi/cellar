/// A [PartStore] that forwards every call to `inner`, and reads the counters
/// and contents of the [MemoryPartStore] at its core. A test that changes one
/// call extends this class, overrides that call and calls `super` for the rest.
/// Never shipped.
library;

import 'dart:typed_data';

import 'package:cellar/src/backends/part_store/part_store.dart';
import 'package:cellar/testing.dart' show MemoryPartStore;

/// A forwarding store over [inner].
class ForwardingPartStore implements PartStore {
  /// A store that forwards to [inner].
  ForwardingPartStore(this.inner);

  /// A store over a fresh [MemoryPartStore].
  ForwardingPartStore.memory({
    int maxValueBytes = 64 * 1024,
    bool conditions = true,
  }) : this(
         MemoryPartStore(maxValueBytes: maxValueBytes, conditions: conditions),
       );

  /// The store every call is forwarded to.
  final PartStore inner;

  /// The memory store at the core of this store, for its counters and
  /// contents.
  MemoryPartStore get memory {
    final store = inner;
    if (store is MemoryPartStore) return store;
    if (store is ForwardingPartStore) return store.memory;
    throw StateError('no MemoryPartStore under this store');
  }

  @override
  int get maxValueBytes => inner.maxValueBytes;

  @override
  PartStoreCapabilities get capabilities => inner.capabilities;

  @override
  Future<PartRecord?> readRecord(String key) => inner.readRecord(key);

  @override
  Future<String?> writeRecord(
    String key,
    Uint8List value, {
    String? ifMatch,
    bool ifAbsent = false,
  }) => inner.writeRecord(key, value, ifMatch: ifMatch, ifAbsent: ifAbsent);

  @override
  Future<void> deleteRecord(String key, {String? ifMatch}) =>
      inner.deleteRecord(key, ifMatch: ifMatch);

  @override
  Future<PartKeyPage> listRecords(
    String prefix, {
    String? cursor,
    required int limit,
  }) => inner.listRecords(prefix, cursor: cursor, limit: limit);

  @override
  Future<void> putPart(String generation, int index, Uint8List bytes) =>
      inner.putPart(generation, index, bytes);

  @override
  Future<Uint8List?> readPart(
    String generation,
    int index, {
    int start = 0,
    int? length,
  }) => inner.readPart(generation, index, start: start, length: length);

  @override
  Future<void> deleteParts(String generation) => inner.deleteParts(generation);

  @override
  Future<PartKeyPage> listGenerations({String? cursor, required int limit}) =>
      inner.listGenerations(cursor: cursor, limit: limit);

  /// The holds of the memory store at the core, as [MemoryPartStore] offers.
  Future<PartHold> holdShared(String generation) =>
      memory.holdShared(generation);

  /// See [MemoryPartStore.tryHoldExclusive].
  Future<PartHold?> tryHoldExclusive(String generation) =>
      memory.tryHoldExclusive(generation);

  // ── Counters and contents of the memory store at the core ──────────────

  /// See [MemoryPartStore.largestValue].
  int get largestValue => memory.largestValue;

  /// See [MemoryPartStore.recordCount].
  int get recordCount => memory.recordCount;

  /// See [MemoryPartStore.partCount].
  int get partCount => memory.partCount;

  /// See [MemoryPartStore.partReads].
  int get partReads => memory.partReads;

  /// See [MemoryPartStore.partPuts].
  int get partPuts => memory.partPuts;

  /// See [MemoryPartStore.partDeletes].
  int get partDeletes => memory.partDeletes;

  /// See [MemoryPartStore.recordWrites].
  int get recordWrites => memory.recordWrites;

  /// See [MemoryPartStore.recordKeys].
  List<String> get recordKeys => memory.recordKeys;

  /// See [MemoryPartStore.partGenerations].
  Set<String> get partGenerations => memory.partGenerations;

  /// See [MemoryPartStore.hasPart].
  bool hasPart(String generation, int index) =>
      memory.hasPart(generation, index);

  /// See [MemoryPartStore.partIndices].
  List<int> partIndices(String generation) => memory.partIndices(generation);

  /// See [MemoryPartStore.restampRecord].
  void restampRecord(String key, DateTime when) =>
      memory.restampRecord(key, when);

  /// See [MemoryPartStore.flipPartByte].
  void flipPartByte(String generation, int index) =>
      memory.flipPartByte(generation, index);
}
