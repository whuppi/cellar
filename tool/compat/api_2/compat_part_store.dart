/// The part store the `partStore` fixtures run on: a map of records and parts, held
/// in memory, with the contract's compare-and-set on each record's etag
/// (`PartStore` in lib/src/backends/part_store/part_store.dart). Its behaviour is
/// MemoryPartStore's, so a run on it and a run on the memory store agree. After a
/// run the driver packs it as a folder (`entries`), and a later run loads it back
/// (`fromEntries`); the file-system side is in part_folder.dart.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:cellar/backend.dart'
    show PartKeyPage, PartRecord, PartStore, PartStoreCapabilities;
import 'package:cellar/cellar.dart' show PreconditionFailedError;

/// The largest value a fixture store takes for one record or one part.
const int compatPartMaxValueBytes = 64 * 1024;

/// The lowercase hex of [text]'s UTF-8 bytes: a file name that a case-insensitive
/// disk keeps apart from every other name.
String _hex(String text) => [
  for (final byte in utf8.encode(text)) byte.toRadixString(16).padLeft(2, '0'),
].join();

/// The text that [hex] encodes.
String _unhex(String hex) => utf8.decode([
  for (var i = 0; i < hex.length; i += 2)
    int.parse(hex.substring(i, i + 2), radix: 16),
]);

/// A [PartStore] held in memory, with an etag on every record.
final class CompatPartStore implements PartStore {
  /// A store holding the records and parts of [entries], which are the files
  /// [entries] of a store wrote. Each record gets a new etag.
  factory CompatPartStore.fromEntries(
    Map<String, Uint8List> entries, {
    int maxValueBytes = compatPartMaxValueBytes,
  }) {
    final store = CompatPartStore(maxValueBytes: maxValueBytes);
    for (final entry in entries.entries) {
      final path = entry.key;
      if (path.startsWith('records/')) {
        final key = _unhex(path.substring('records/'.length));
        store._records[key] = entry.value;
        store._revs[key] = '${++store._revCounter}';
      } else if (path.startsWith('parts/')) {
        final name = path.substring('parts/'.length);
        final dot = name.lastIndexOf('.');
        final generation = _unhex(name.substring(0, dot));
        final index = int.parse(name.substring(dot + 1));
        store._parts[_partKey(generation, index)] = entry.value;
      } else {
        throw FormatException('$path is not a record or a part of the store');
      }
    }
    return store;
  }

  /// An empty store that takes values up to [maxValueBytes].
  CompatPartStore({this.maxValueBytes = compatPartMaxValueBytes});

  @override
  final int maxValueBytes;

  /// The store is held by one instance, so it sees no holds of another.
  @override
  PartStoreCapabilities get capabilities =>
      const PartStoreCapabilities(conditions: true, holds: null);

  final Map<String, Uint8List> _records = {};
  final Map<String, String> _revs = {};
  final Map<String, Uint8List> _parts = {};
  int _revCounter = 0;

  /// The store's files, by their path under the bucket folder: each record as
  /// `records/<hex of its key>` and each part as `parts/<hex of its generation>.<index>`.
  Map<String, Uint8List> get entries => {
    for (final entry in _records.entries)
      'records/${_hex(entry.key)}': entry.value,
    for (final entry in _parts.entries)
      'parts/${_partName(entry.key)}': entry.value,
  };

  static String _partKey(String generation, int index) =>
      '$generation\u0000$index';

  static String _partName(String partKey) {
    final split = partKey.indexOf('\u0000');
    return '${_hex(partKey.substring(0, split))}.${partKey.substring(split + 1)}';
  }

  void _checkSize(int length) {
    if (length > maxValueBytes) {
      throw RangeError(
        'value of $length bytes is above the store limit of $maxValueBytes bytes',
      );
    }
  }

  @override
  Future<PartRecord?> readRecord(String key) async {
    final value = _records[key];
    if (value == null) return null;
    return PartRecord(value: Uint8List.fromList(value), etag: _revs[key]);
  }

  @override
  Future<String?> writeRecord(
    String key,
    Uint8List value, {
    String? ifMatch,
    bool ifAbsent = false,
  }) async {
    if (ifAbsent && ifMatch != null) {
      throw ArgumentError('ifAbsent and ifMatch cannot be given together');
    }
    final actual = _revs[key];
    if (ifAbsent && actual != null) {
      throw PreconditionFailedError(key, expected: null, actual: actual);
    }
    if (ifMatch != null && actual != ifMatch) {
      throw PreconditionFailedError(key, expected: ifMatch, actual: actual);
    }
    _checkSize(value.length);
    _records[key] = Uint8List.fromList(value);
    final rev = '${++_revCounter}';
    _revs[key] = rev;
    return rev;
  }

  @override
  Future<void> deleteRecord(String key, {String? ifMatch}) async {
    final actual = _revs[key];
    if (ifMatch != null && actual != ifMatch) {
      throw PreconditionFailedError(key, expected: ifMatch, actual: actual);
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
    if (limit < 1) {
      throw ArgumentError.value(limit, 'limit', 'must be at least 1');
    }
    final keys = [
      for (final key in _records.keys)
        if (key.startsWith(prefix) &&
            (cursor == null || key.compareTo(cursor) > 0))
          key,
    ]..sort();
    final page = keys.take(limit).toList();
    return PartKeyPage(
      keys: page,
      cursor: keys.length > page.length ? page.last : null,
    );
  }

  @override
  Future<void> putPart(String generation, int index, Uint8List bytes) async {
    _checkSize(bytes.length);
    _parts[_partKey(generation, index)] = Uint8List.fromList(bytes);
  }

  @override
  Future<Uint8List?> readPart(
    String generation,
    int index, {
    int start = 0,
    int? length,
  }) async {
    final bytes = _parts[_partKey(generation, index)];
    if (bytes == null) return null;
    final end = length == null || start + length > bytes.length
        ? bytes.length
        : start + length;
    return start < end ? bytes.sublist(start, end) : Uint8List(0);
  }

  @override
  Future<void> deleteParts(String generation) async {
    _parts.removeWhere((key, _) => key.startsWith('$generation\u0000'));
  }

  @override
  Future<PartKeyPage> listGenerations({
    String? cursor,
    required int limit,
  }) async {
    if (limit < 1) {
      throw ArgumentError.value(limit, 'limit', 'must be at least 1');
    }
    final generations = {
      for (final key in _parts.keys) key.substring(0, key.indexOf('\u0000')),
    }.toList()..sort();
    final rest = [
      for (final generation in generations)
        if (cursor == null || generation.compareTo(cursor) > 0) generation,
    ];
    final page = rest.take(limit).toList();
    return PartKeyPage(
      keys: page,
      cursor: rest.length > page.length ? page.last : null,
    );
  }
}
