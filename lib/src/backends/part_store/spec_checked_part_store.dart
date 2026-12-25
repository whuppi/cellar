/// The part store's door: the one object the engine changes the caller's store
/// through. Each change takes a [MayChange] first, checks that the name it
/// changes is one the part store spec lists, and only then reaches the store.
/// Reads and the store's own facts are forwarded unchanged.
library;

import 'dart:typed_data';

import 'package:cellar/src/backends/part_store/part_store.dart';
import 'package:cellar/src/backends/part_store/store/store_mark.dart';
import 'package:cellar/src/format/name_check.dart';
import 'package:cellar/src/format/specs/part_store/format_1_0.dart';

/// The engine's door in front of a caller's [PartStore].
final class SpecCheckedPartStore {
  /// The door in front of [_inner].
  const SpecCheckedPartStore(this._inner);

  final PartStore _inner;

  /// The largest value the store accepts.
  int get maxValueBytes => _inner.maxValueBytes;

  /// Whether the store checks conditions in its own writes.
  bool get conditions => _inner.conditions;

  /// The holds of the store, or null when it has none.
  PartHolds? get holds => _inner.holds;

  /// Refuses a change that a token made for another door would make.
  void _refuseForeign(MayChange leave) {
    if (identical(leave.store, this)) return;
    throw StateError('a MayChange made for another part store');
  }

  /// The record at [key], or null when the key holds none.
  Future<PartRecord?> readRecord(String key) => _inner.readRecord(key);

  /// Writes the record at [key]; see [PartStore.writeRecord].
  Future<String?> writeRecord(
    MayChange leave,
    String key,
    Uint8List value, {
    String? ifRev,
    bool ifAbsent = false,
  }) {
    _refuseForeign(leave);
    checkChangingName(partStoreFormat1_0, key, call: 'writeRecord');
    return _inner.writeRecord(key, value, ifRev: ifRev, ifAbsent: ifAbsent);
  }

  /// Deletes the record at [key]; see [PartStore.deleteRecord]. Only the
  /// whole-bucket clear passes [reserved], to remove a name the spec does not
  /// list.
  Future<void> deleteRecord(
    MayChange leave,
    String key, {
    String? ifRev,
    bool reserved = false,
  }) {
    _refuseForeign(leave);
    if (!reserved) {
      checkChangingName(partStoreFormat1_0, key, call: 'deleteRecord');
    }
    return _inner.deleteRecord(key, ifRev: ifRev);
  }

  /// Up to [limit] record keys that begin with [prefix], after [cursor].
  Future<PartKeyPage> listRecords(
    String prefix, {
    String? cursor,
    required int limit,
  }) => _inner.listRecords(prefix, cursor: cursor, limit: limit);

  /// Stores [bytes] as part [index] of [generation]; see
  /// [PartStore.putPart].
  Future<void> putPart(
    MayChange leave,
    String generation,
    int index,
    Uint8List bytes,
  ) {
    _refuseForeign(leave);
    checkChangingName(
      partStoreFormat1_0,
      'part-space/$generation/$index',
      call: 'putPart',
    );
    return _inner.putPart(generation, index, bytes);
  }

  /// The bytes of part [index] of [generation] from [start], or null when it is
  /// absent; see [PartStore.readPart].
  Future<Uint8List?> readPart(
    String generation,
    int index, {
    int start = 0,
    int? length,
  }) => _inner.readPart(generation, index, start: start, length: length);

  /// Removes every part of [generation]; see [PartStore.deleteParts].
  Future<void> deleteParts(MayChange leave, String generation) {
    _refuseForeign(leave);
    checkChangingName(
      partStoreFormat1_0,
      'part-space/$generation/0',
      call: 'deleteParts',
    );
    return _inner.deleteParts(generation);
  }

  /// Up to [limit] generations that hold at least one part, after [cursor].
  Future<PartKeyPage> listGenerations({String? cursor, required int limit}) =>
      _inner.listGenerations(cursor: cursor, limit: limit);
}
