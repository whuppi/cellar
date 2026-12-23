/// The part store's door: a decorator that checks every name a changing call
/// names against the current part store spec before the call reaches the
/// caller's store, and forwards every other member unchanged.
library;

import 'dart:typed_data';

import 'package:cellar/src/backends/part_store/part_store.dart';
import 'package:cellar/src/format/name_check.dart';
import 'package:cellar/src/format/specs/part_store/format_1_0.dart';

/// A [PartStore] that refuses to create, change or remove a record or part
/// whose name the part store spec does not list.
final class SpecCheckedPartStore implements PartStore {
  /// The door in front of [_inner].
  const SpecCheckedPartStore(this._inner);

  final PartStore _inner;

  /// The store under the door, for the one call that may remove a reserved
  /// record no rule lists: the whole-bucket clear (S4).
  PartStore get unchecked => _inner;

  @override
  int get maxValueBytes => _inner.maxValueBytes;

  @override
  bool get conditions => _inner.conditions;

  @override
  PartHolds? get holds => _inner.holds;

  @override
  Future<PartRecord?> readRecord(String key) => _inner.readRecord(key);

  @override
  Future<String?> writeRecord(
    String key,
    Uint8List value, {
    String? ifRev,
    bool ifAbsent = false,
  }) {
    checkChangingName(partStoreFormat1_0, key, call: 'writeRecord');
    return _inner.writeRecord(key, value, ifRev: ifRev, ifAbsent: ifAbsent);
  }

  @override
  Future<void> deleteRecord(String key, {String? ifRev}) {
    checkChangingName(partStoreFormat1_0, key, call: 'deleteRecord');
    return _inner.deleteRecord(key, ifRev: ifRev);
  }

  @override
  Future<PartKeyPage> listRecords(
    String prefix, {
    String? cursor,
    required int limit,
  }) => _inner.listRecords(prefix, cursor: cursor, limit: limit);

  @override
  Future<void> putPart(String generation, int index, Uint8List bytes) {
    checkChangingName(
      partStoreFormat1_0,
      'part-space/$generation/$index',
      call: 'putPart',
    );
    return _inner.putPart(generation, index, bytes);
  }

  @override
  Future<Uint8List?> readPart(String generation, int index) =>
      _inner.readPart(generation, index);

  @override
  Future<void> deletePart(String generation, int index) {
    checkChangingName(
      partStoreFormat1_0,
      'part-space/$generation/$index',
      call: 'deletePart',
    );
    return _inner.deletePart(generation, index);
  }

  @override
  Future<PartKeyPage> listGenerations({String? cursor, required int limit}) =>
      _inner.listGenerations(cursor: cursor, limit: limit);
}
