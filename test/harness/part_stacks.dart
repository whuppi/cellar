import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/src/foundation/event_loop/event_loop.dart';

import './forwarding_part_store.dart';

/// A [PartStoreBackend] over a fresh [ForwardingPartStore], with [partSize] bytes
/// per part and the store's value limit at [maxValueBytes].
PartStoreBackend partStoreBackend({
  int partSize = 64,
  int maxValueBytes = 64 * 1024,
  bool conditions = true,
  bool checksum = false,
  bool verifyReads = false,
  ForwardingPartStore? store,
}) {
  final backing =
      store ??
      ForwardingPartStore.memory(
        maxValueBytes: maxValueBytes,
        conditions: conditions,
      );
  return PartStoreBackend(
    store: backing,
    partSize: partSize,
    checksum: checksum,
    verifyReads: verifyReads,
  );
}

/// The object key order of a store's records, read straight from [store].
List<String> partStoreRecordKeys(ForwardingPartStore store) => store.recordKeys;

/// A [ForwardingPartStore] that can fail its next record write and can delay its
/// return after a write, as a slow store does.
final class FaultyPartStore extends ForwardingPartStore {
  FaultyPartStore() : super.memory(maxValueBytes: 64 * 1024);

  bool _failNext = false;

  /// Makes the next record write fail like a full store's commit.
  void failNextWrite() => _failNext = true;

  /// Turns to wait after each record write before returning, asked once per
  /// write; null if none.
  int Function()? turns;

  @override
  Future<String?> writeRecord(
    String key,
    Uint8List value, {
    String? ifMatch,
    bool ifAbsent = false,
  }) async {
    if (_failNext) {
      _failNext = false;
      throw const WriteError('injected', cause: 'a full store');
    }
    final rev = await super.writeRecord(
      key,
      value,
      ifMatch: ifMatch,
      ifAbsent: ifAbsent,
    );
    final n = turns?.call() ?? 0;
    for (var i = 0; i < n; i++) {
      await eventLoopTurn();
    }
    return rev;
  }
}

/// Stores the object at [key] in [store] as written at [when], without
/// touching its bytes.
Future<void> restampPartObject(
  ForwardingPartStore store,
  String key,
  DateTime when,
) async {
  final record = await store.readRecord(key);
  if (record == null) return;
  final raw = (jsonDecode(utf8.decode(record.value)) as Map)
      .cast<String, Object?>();
  raw['writtenAt'] = when.toUtc().millisecondsSinceEpoch;
  await store.writeRecord(
    key,
    Uint8List.fromList(utf8.encode(jsonEncode(raw))),
  );
}

/// The generations of [store] whose parts no record names.
Future<List<String>> orphanGenerations(ForwardingPartStore store) async {
  final named = <Object?>{};
  for (final key in store.recordKeys) {
    final record = await store.memory.readRecord(key);
    if (record == null) continue;
    named.add((jsonDecode(utf8.decode(record.value)) as Map)['generation']);
  }
  return [
    for (final generation in store.partGenerations)
      if (!named.contains(generation)) 'parts $generation',
  ];
}

/// Writes into [store] the record and the one part of an object at [key],
/// without the key rule, as a store written by an older version holds it.
Future<void> plantPartObject(
  ForwardingPartStore store,
  String key,
  Uint8List bytes, {
  int partSize = 64,
}) async {
  String hex(int value, int width) =>
      value.toRadixString(16).padLeft(width, '0');
  final generation = hex(store.recordCount, 16) + hex(key.length, 16);
  if (bytes.isNotEmpty) {
    await store.putPart(generation, 0, bytes);
  }
  final record = <String, Object?>{
    'v': 1,
    'rev': 'r${hex(key.hashCode, 24)}',
    'generation': generation,
    'partCount': bytes.isEmpty ? 0 : 1,
    'partSize': partSize,
    'size': bytes.length,
    'contentType': null,
    'metadata': <String, String>{},
    'writtenAt': 0,
  };
  await store.writeRecord(
    key,
    Uint8List.fromList(utf8.encode(jsonEncode(record))),
  );
}
