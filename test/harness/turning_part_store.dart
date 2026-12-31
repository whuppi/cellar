import 'dart:math';
import 'dart:typed_data';

import 'package:cellar/src/backends/part_store/part_store.dart';
import 'package:cellar/src/contract/list_page.dart' show cursorKey;
import 'package:cellar/src/foundation/event_loop/event_loop.dart';

import 'forwarding_part_store.dart';

/// A part store in memory whose every answer takes a turn of the event loop, as
/// the answer of a database or a server does.
///
/// Its listing keeps the keys in order between two writes. The memory store
/// sorts all of them for every page, which would be this fake's own block in a
/// measurement of the engine.
final class TurningPartStore extends ForwardingPartStore {
  /// A store that takes values up to [maxValueBytes] bytes. With [handsOver] it
  /// keeps the list that is put and answers a whole part with it, where the store
  /// in memory copies both ways, each time in one step. A reader must not write
  /// over such a part.
  TurningPartStore({super.maxValueBytes, this.handsOver = false})
    : super.memory();

  /// Whether a whole part is kept and answered with no copy.
  final bool handsOver;
  final Map<(String, int), Uint8List> _put = {};

  List<String>? _ordered;

  @override
  Future<PartRecord?> readRecord(String key) async {
    final record = await super.readRecord(key);
    await eventLoopTurn();
    return record;
  }

  @override
  Future<String?> writeRecord(
    String key,
    Uint8List value, {
    String? ifMatch,
    bool ifAbsent = false,
  }) async {
    _ordered = null;
    final etag = await super.writeRecord(
      key,
      value,
      ifMatch: ifMatch,
      ifAbsent: ifAbsent,
    );
    await eventLoopTurn();
    return etag;
  }

  @override
  Future<void> deleteRecord(String key, {String? ifMatch}) async {
    _ordered = null;
    await super.deleteRecord(key, ifMatch: ifMatch);
    await eventLoopTurn();
  }

  @override
  Future<PartKeyPage> listRecords(
    String prefix, {
    String? cursor,
    required int limit,
  }) async {
    final keys = _ordered ??= memory.recordKeys;
    await eventLoopTurn();
    final after = cursorKey(cursor, 'r', prefix);
    var low = 0;
    var high = after == null ? 0 : keys.length;
    while (low < high) {
      final middle = (low + high) ~/ 2;
      if (keys[middle].compareTo(after!) > 0) {
        high = middle;
      } else {
        low = middle + 1;
      }
    }
    final page = <String>[];
    var at = low;
    for (; at < keys.length && page.length < limit; at++) {
      if (keys[at].startsWith(prefix)) page.add(keys[at]);
    }
    return PartKeyPage(
      keys: page,
      cursor: at < keys.length && page.isNotEmpty ? 'r${page.last}' : null,
    );
  }

  @override
  Future<PartKeyPage> listGenerations({
    String? cursor,
    required int limit,
  }) async {
    final page = await super.listGenerations(cursor: cursor, limit: limit);
    await eventLoopTurn();
    return page;
  }

  @override
  Future<void> putPart(String generation, int index, Uint8List bytes) async {
    if (handsOver) {
      _put[(generation, index)] = bytes;
      // The store in memory still lists the generation.
      await super.putPart(generation, index, Uint8List(0));
    } else {
      await super.putPart(generation, index, bytes);
    }
    await eventLoopTurn();
  }

  @override
  Future<Uint8List?> readPart(
    String generation,
    int index, {
    int start = 0,
    int? length,
  }) async {
    final put = _put[(generation, index)];
    final Uint8List? bytes;
    if (put == null) {
      bytes = await super.readPart(
        generation,
        index,
        start: start,
        length: length,
      );
    } else if (start == 0 && length == null) {
      bytes = put;
    } else {
      final from = min(start, put.length);
      final to = length == null ? put.length : min(from + length, put.length);
      bytes = put.sublist(from, to);
    }
    await eventLoopTurn();
    return bytes;
  }

  @override
  Future<void> deleteParts(String generation) async {
    await super.deleteParts(generation);
    _put.removeWhere((part, _) => part.$1 == generation);
    await eventLoopTurn();
  }
}
