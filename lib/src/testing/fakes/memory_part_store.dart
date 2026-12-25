import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:cellar/src/backends/part_store/part_store.dart';
import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/contract/list_page.dart';

/// A [PartStore] in memory with a value limit, for tests and for authors
/// trying their own layout.
///
/// It throws a [RangeError] on any record or part above [maxValueBytes] and
/// counts the largest value it was ever given, so a test can prove the engine
/// stays under the limit. It also keeps the locks of [PartHolds] in memory,
/// shared by every engine that is given this store, so two engines on one
/// store see each other as two tabs do.
final class MemoryPartStore implements PartStore, PartHolds {
  /// A store that takes values up to [maxValueBytes] bytes.
  ///
  /// With [conditions] true (the default) every record has a revision that
  /// changes on every write, and conditional writes and deletes check it.
  /// With it false a write is last-writer-wins and no revision is kept.
  MemoryPartStore({this.maxValueBytes = 64 * 1024, this.conditions = true});

  @override
  final int maxValueBytes;

  /// Whether this store checks the revision of a record in its own changes.
  @override
  final bool conditions;

  final Map<String, Uint8List> _records = {};
  final Map<String, String> _revs = {};
  final Map<String, Uint8List> _parts = {};
  int _revCounter = 0;

  /// The largest value, in bytes, this store has been given as a record or a
  /// part.
  int largestValue = 0;

  /// How many records exist now.
  int get recordCount => _records.length;

  /// How many parts exist now.
  int get partCount => _parts.length;

  /// How many calls have read a part.
  int partReads = 0;

  /// How many calls have put a part.
  int partPuts = 0;

  /// How many calls have deleted a part.
  int partDeletes = 0;

  /// How many record writes this store has accepted.
  int recordWrites = 0;

  /// The record keys that exist now, sorted.
  List<String> get recordKeys => _records.keys.toList()..sort();

  /// Whether a part exists at [generation], [index].
  bool hasPart(String generation, int index) =>
      _parts.containsKey(_partKey(generation, index));

  /// The generations that hold at least one part now.
  Set<String> get partGenerations => {
    for (final key in _parts.keys) key.split('\u0000').first,
  };

  /// The indices of the parts [generation] holds now, sorted.
  List<int> partIndices(String generation) {
    final prefix = '$generation\u0000';
    final indices = <int>[];
    for (final key in _parts.keys) {
      if (!key.startsWith(prefix)) continue;
      final index = int.tryParse(key.substring(prefix.length));
      if (index != null) indices.add(index);
    }
    return indices..sort();
  }

  /// Test hook: stores the object at [key] as written at [when], without
  /// touching its bytes, synchronously; an age stamp the record carries becomes
  /// [when] too.
  void restampRecord(String key, DateTime when) {
    final record = _records[key];
    if (record == null) return;
    final decoded = jsonDecode(utf8.decode(record)) as Map;
    final utc = when.toUtc();
    decoded['writtenAt'] = utc.millisecondsSinceEpoch;
    if (decoded.containsKey('agedFrom')) {
      decoded['agedFrom'] = utc.microsecondsSinceEpoch;
    }
    _records[key] = Uint8List.fromList(utf8.encode(jsonEncode(decoded)));
  }

  /// Test hook: flips one byte in the middle of part [index] of [generation],
  /// as damage to the store would.
  void flipPartByte(String generation, int index) {
    final key = _partKey(generation, index);
    final bytes = _parts[key];
    if (bytes == null) throw StateError('no part ($generation, $index)');
    bytes[bytes.length ~/ 2] ^= 0xFF;
  }

  String _partKey(String generation, int index) => '$generation\u0000$index';

  void _checkSize(int length) {
    if (length > largestValue) largestValue = length;
    if (length > maxValueBytes) {
      throw RangeError(
        'value of $length bytes is above the store limit of '
        '$maxValueBytes bytes',
      );
    }
  }

  @override
  Future<PartRecord?> readRecord(String key) async {
    final value = _records[key];
    if (value == null) return null;
    return PartRecord(
      value: Uint8List.fromList(value),
      etag: conditions ? _revs[key] : null,
    );
  }

  @override
  Future<String?> writeRecord(
    String key,
    Uint8List value, {
    String? ifRev,
    bool ifAbsent = false,
  }) async {
    if (!conditions && (ifAbsent || ifRev != null)) {
      throw PreconditionFailedError(key, expected: ifRev, actual: null);
    }
    if (ifAbsent && ifRev != null) {
      throw ArgumentError('ifAbsent and ifRev cannot be given together');
    }
    if (conditions) {
      final actual = _records.containsKey(key) ? _revs[key] : null;
      if (ifAbsent && actual != null) {
        throw PreconditionFailedError(key, expected: null, actual: actual);
      }
      if (ifRev != null && actual != ifRev) {
        throw PreconditionFailedError(key, expected: ifRev, actual: actual);
      }
    }
    _checkSize(value.length);
    _records[key] = Uint8List.fromList(value);
    recordWrites++;
    if (!conditions) return null;
    final rev = '${++_revCounter}';
    _revs[key] = rev;
    return rev;
  }

  @override
  Future<void> deleteRecord(String key, {String? ifRev}) async {
    if (!conditions && ifRev != null) {
      throw PreconditionFailedError(key, expected: ifRev, actual: null);
    }
    if (conditions && ifRev != null) {
      final actual = _records.containsKey(key) ? _revs[key] : null;
      if (actual != ifRev) {
        throw PreconditionFailedError(key, expected: ifRev, actual: actual);
      }
    }
    _records.remove(key);
    _revs.remove(key);
  }

  @override
  Future<PartKeyPage> listRecords(
    String prefix, {
    String? cursor,
    required int limit,
  }) async {
    validatePageLimit(limit);
    final after = cursorKey(cursor, 'r', prefix);
    final keys = [
      for (final key in _records.keys)
        if (key.startsWith(prefix) &&
            (after == null || key.compareTo(after) > 0))
          key,
    ]..sort();
    final page = keys.take(limit).toList();
    return PartKeyPage(
      keys: page,
      cursor: keys.length > page.length ? 'r${page.last}' : null,
    );
  }

  @override
  Future<void> putPart(String generation, int index, Uint8List bytes) async {
    _checkSize(bytes.length);
    _parts[_partKey(generation, index)] = Uint8List.fromList(bytes);
    partPuts++;
  }

  @override
  Future<Uint8List?> readPart(
    String generation,
    int index, {
    int start = 0,
    int? length,
  }) async {
    RangeError.checkNotNegative(start, 'start');
    if (length != null) RangeError.checkNotNegative(length, 'length');
    partReads++;
    final bytes = _parts[_partKey(generation, index)];
    if (bytes == null) return null;
    final end = length == null || start + length > bytes.length
        ? bytes.length
        : start + length;
    return start < end ? bytes.sublist(start, end) : Uint8List(0);
  }

  @override
  Future<void> deleteParts(String generation) async {
    final prefix = '$generation\u0000';
    final keys = [
      for (final key in _parts.keys)
        if (key.startsWith(prefix)) key,
    ];
    for (final key in keys) {
      partDeletes++;
      _parts.remove(key);
    }
  }

  @override
  Future<PartKeyPage> listGenerations({
    String? cursor,
    required int limit,
  }) async {
    validatePageLimit(limit);
    final after = cursorKey(cursor, 'g', '');
    final generations = <String>{
      for (final key in _parts.keys) key.split('\u0000').first,
    }.toList()..sort();
    final rest = [
      for (final generation in generations)
        if (after == null || generation.compareTo(after) > 0) generation,
    ];
    final page = rest.take(limit).toList();
    return PartKeyPage(
      keys: page,
      cursor: rest.length > page.length ? 'g${page.last}' : null,
    );
  }

  // ── Holds ───────────────────────────────────────────────────────────

  final Map<String, int> _shared = {};
  final Set<String> _exclusive = {};
  final Map<String, List<Completer<void>>> _waiting = {};

  @override
  Future<Future<void> Function()> holdRead(String generation) async {
    while (_exclusive.contains(generation)) {
      final done = Completer<void>();
      _waiting.putIfAbsent(generation, () => []).add(done);
      await done.future;
    }
    _shared[generation] = (_shared[generation] ?? 0) + 1;
    var released = false;
    return () async {
      if (released) return;
      released = true;
      final left = _shared[generation]! - 1;
      if (left == 0) {
        _shared.remove(generation);
      } else {
        _shared[generation] = left;
      }
    };
  }

  @override
  Future<Future<void> Function()?> tryExclusive(String generation) async {
    if (_exclusive.contains(generation) || (_shared[generation] ?? 0) > 0) {
      return null;
    }
    _exclusive.add(generation);
    var released = false;
    return () async {
      if (released) return;
      released = true;
      _exclusive.remove(generation);
      final waiting = _waiting.remove(generation);
      if (waiting != null) {
        for (final waiter in waiting) {
          if (!waiter.isCompleted) waiter.complete();
        }
      }
    };
  }

  @override
  PartHolds? get holds => this;
}
