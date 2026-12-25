/// A [MemoryPartStore] with the faults a part-store test names: a delete that
/// fails once, a read that fails on its second call, a short part, a hook after
/// each record write, and a store without holds. Never shipped.
library;

import 'dart:typed_data';

import 'package:cellar/src/backends/part_store/part_store.dart';
import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/testing.dart' show MemoryPartStore;

/// A memory part store that fails and counts as a test asks.
final class FailingPartStore extends MemoryPartStore {
  /// A store with holds, unless [holdless] is true.
  FailingPartStore({this.holdless = false}) : super();

  /// Whether this store offers no [PartHolds], as a store across processes
  /// without locks does.
  final bool holdless;

  String? _failDelete;
  String? _failRead;
  int _readsOfFailRead = 0;

  /// Whether a part of index 0 is answered one byte short.
  bool shortFirstPart = false;

  /// A hook the store awaits after each record write.
  Future<void> Function(String key)? afterWrite;

  /// How many record, part and listing calls this store has taken.
  int touches = 0;

  /// How many calls removed the parts of a generation.
  int deletePartsCalls = 0;

  /// The next [deleteRecord] of [key] throws a [WriteError] once.
  void failNextDeleteOf(String key) => _failDelete = key;

  /// The second [readRecord] of [key] from now throws a [StateError] once.
  void failSecondReadOf(String key) {
    _failRead = key;
    _readsOfFailRead = 0;
  }

  @override
  PartHolds? get holds => holdless ? null : super.holds;

  @override
  Future<PartRecord?> readRecord(String key) async {
    touches++;
    if (key == _failRead && ++_readsOfFailRead == 2) {
      _failRead = null;
      throw StateError('injected read fault on $key');
    }
    return super.readRecord(key);
  }

  @override
  Future<String?> writeRecord(
    String key,
    Uint8List value, {
    String? ifRev,
    bool ifAbsent = false,
  }) async {
    touches++;
    final rev = await super.writeRecord(
      key,
      value,
      ifRev: ifRev,
      ifAbsent: ifAbsent,
    );
    await afterWrite?.call(key);
    return rev;
  }

  @override
  Future<void> deleteRecord(String key, {String? ifRev}) {
    touches++;
    if (key == _failDelete) {
      _failDelete = null;
      throw WriteError(key, cause: 'injected delete fault');
    }
    return super.deleteRecord(key, ifRev: ifRev);
  }

  @override
  Future<void> putPart(String generation, int index, Uint8List bytes) {
    touches++;
    return super.putPart(generation, index, bytes);
  }

  @override
  Future<void> deleteParts(String generation) {
    touches++;
    deletePartsCalls++;
    return super.deleteParts(generation);
  }

  @override
  Future<Uint8List?> readPart(String generation, int index) async {
    touches++;
    final bytes = await super.readPart(generation, index);
    if (!shortFirstPart || index != 0 || bytes == null) return bytes;
    return Uint8List.sublistView(bytes, 0, bytes.length - 1);
  }
}
