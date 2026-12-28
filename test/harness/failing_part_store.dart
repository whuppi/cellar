/// Part stores with the faults a part-store test names: a delete that fails
/// once, a read that fails on its second call, a short part, a hook after each
/// record write, a store without holds, and a hole at one index. Each extends
/// the forwarding store, so a fault is one override. Never shipped.
library;

import 'dart:typed_data';

import 'package:cellar/src/backends/part_store/part_store.dart';
import 'package:cellar/src/contract/errors.dart';

import 'forwarding_part_store.dart';

/// A memory part store that fails and counts as a test asks.
final class FailingPartStore extends ForwardingPartStore {
  /// A store with holds, unless [holdless] is true.
  FailingPartStore({this.holdless = false}) : super.memory();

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
  PartStoreCapabilities get capabilities => PartStoreCapabilities(
    conditions: super.capabilities.conditions,
    holds: holdless ? null : memory,
  );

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
    String? ifMatch,
    bool ifAbsent = false,
  }) async {
    touches++;
    final rev = await super.writeRecord(
      key,
      value,
      ifMatch: ifMatch,
      ifAbsent: ifAbsent,
    );
    await afterWrite?.call(key);
    return rev;
  }

  @override
  Future<void> deleteRecord(String key, {String? ifMatch}) {
    touches++;
    if (key == _failDelete) {
      _failDelete = null;
      throw WriteError(key, cause: 'injected delete fault');
    }
    return super.deleteRecord(key, ifMatch: ifMatch);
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
  Future<Uint8List?> readPart(
    String generation,
    int index, {
    int start = 0,
    int? length,
  }) async {
    touches++;
    final bytes = await super.readPart(
      generation,
      index,
      start: start,
      length: length,
    );
    if (!shortFirstPart || index != 0 || bytes == null) return bytes;
    return Uint8List.sublistView(bytes, 0, bytes.length - 1);
  }
}

/// A store that answers "no such part" for the one part the test names, as a
/// hole in the middle of an object does. Everything else is forwarded.
final class HoledPartStore extends ForwardingPartStore {
  /// A store over [inner] with part [index] of [generation] missing.
  HoledPartStore(super.inner, {required this.generation, required this.index});

  /// The generation with the hole.
  final String generation;

  /// The index of the missing part.
  final int index;

  @override
  Future<Uint8List?> readPart(
    String generation,
    int index, {
    int start = 0,
    int? length,
  }) => generation == this.generation && index == this.index
      ? Future<Uint8List?>.value(null)
      : super.readPart(generation, index, start: start, length: length);
}
