/// The IndexedDB dump format: every database of a bucket, with its stores,
/// their options and indexes, and every row with its exact key and value, as one
/// JSON document. A browser test run starts with an empty profile, so a web store
/// is moved as this document, not as a database.
///
/// The format is frozen once a dump is committed:
/// - the document is `{"cellarIdbDump": 1, "databases": [...]}`, with each
///   database `{"name", "version", "stores"}`, each store `{"name", "keyPath",
///   "autoIncrement", "indexes", "rows"}`, each index `{"name", "keyPath",
///   "unique", "multiEntry"}`, and each row `{"key", "value"}`;
/// - a key path is `null`, a string, or a list of strings;
/// - a key or a value is tagged `{"t": ..., "v": ...}`: `null` (no `v`), `bool`,
///   `str`, `num` (the Dart text of the number, so `-0.0`, `NaN` and `1.0` stay
///   exact), `arr` (a list), `map` (a map of strings), `u8` (a Uint8Array: `v` is
///   base64 of the bytes), and `blob` (`v` is base64 of the bytes, `type` is the
///   blob's type);
/// - databases, stores and rows are written in the order the caller gives them,
///   and the caller gives them sorted, so the same store gives the same bytes.
///
/// Anything else, a Date, a typed array, a map with a non-string key, is refused
/// with [ArgumentError] when written and [FormatException] when read.
library;

import 'dart:convert';
import 'dart:typed_data';

/// The version this build writes and reads.
const int idbDumpVersion = 1;

/// A Blob: its bytes and its type.
final class IdbBlob {
  const IdbBlob(this.bytes, this.type);

  final Uint8List bytes;
  final String type;
}

/// An index of a store.
final class DumpIndex {
  const DumpIndex({
    required this.name,
    required this.keyPath,
    required this.unique,
    required this.multiEntry,
  });

  final String name;
  final Object? keyPath;
  final bool unique;
  final bool multiEntry;
}

/// One row: its key and its value, as the store holds them.
final class DumpRow {
  const DumpRow(this.key, this.value);

  final Object? key;
  final Object? value;
}

/// One object store.
final class DumpStore {
  const DumpStore({
    required this.name,
    required this.keyPath,
    required this.autoIncrement,
    required this.indexes,
    required this.rows,
  });

  final String name;
  final Object? keyPath;
  final bool autoIncrement;
  final List<DumpIndex> indexes;
  final List<DumpRow> rows;
}

/// One database and its stores.
final class DumpDatabase {
  const DumpDatabase({
    required this.name,
    required this.version,
    required this.stores,
  });

  final String name;
  final int version;
  final List<DumpStore> stores;
}

/// The document of [databases].
String encodeIdbDump(List<DumpDatabase> databases) => jsonEncode({
  'cellarIdbDump': idbDumpVersion,
  'databases': [
    for (final database in databases)
      {
        'name': database.name,
        'version': database.version,
        'stores': [
          for (final store in database.stores)
            {
              'name': store.name,
              'keyPath': _encodeKeyPath(store.keyPath),
              'autoIncrement': store.autoIncrement,
              'indexes': [
                for (final index in store.indexes)
                  {
                    'name': index.name,
                    'keyPath': _encodeKeyPath(index.keyPath),
                    'unique': index.unique,
                    'multiEntry': index.multiEntry,
                  },
              ],
              'rows': [
                for (final row in store.rows)
                  {
                    'key': encodeIdbValue(row.key),
                    'value': encodeIdbValue(row.value),
                  },
              ],
            },
        ],
      },
  ],
});

/// The databases of the document [text]. Throws [FormatException] for a
/// document this build does not read.
List<DumpDatabase> decodeIdbDump(String text) {
  final Object? document = jsonDecode(text);
  if (document is! Map || document['cellarIdbDump'] != idbDumpVersion) {
    throw const FormatException('not an IndexedDB dump of version 1');
  }
  final databases = _list(document['databases'], 'databases');
  return [
    for (final database in databases)
      () {
        final map = _map(database, 'a database');
        return DumpDatabase(
          name: _string(map['name'], 'a database name'),
          version: _int(map['version'], 'a database version'),
          stores: [
            for (final store in _list(map['stores'], 'stores'))
              () {
                final s = _map(store, 'a store');
                return DumpStore(
                  name: _string(s['name'], 'a store name'),
                  keyPath: _decodeKeyPath(s['keyPath']),
                  autoIncrement: _bool(s['autoIncrement'], 'autoIncrement'),
                  indexes: [
                    for (final index in _list(s['indexes'], 'indexes'))
                      () {
                        final i = _map(index, 'an index');
                        return DumpIndex(
                          name: _string(i['name'], 'an index name'),
                          keyPath: _decodeKeyPath(i['keyPath']),
                          unique: _bool(i['unique'], 'unique'),
                          multiEntry: _bool(i['multiEntry'], 'multiEntry'),
                        );
                      }(),
                  ],
                  rows: [
                    for (final row in _list(s['rows'], 'rows'))
                      () {
                        final r = _map(row, 'a row');
                        return DumpRow(
                          decodeIdbValue(r['key']),
                          decodeIdbValue(r['value']),
                        );
                      }(),
                  ],
                );
              }(),
          ],
        );
      }(),
  ];
}

/// The tagged form of a key or a value.
Object? encodeIdbValue(Object? value) {
  if (value == null) return {'t': 'null'};
  if (value is bool) return {'t': 'bool', 'v': value};
  if (value is String) return {'t': 'str', 'v': value};
  if (value is num) return {'t': 'num', 'v': value.toString()};
  if (value is Uint8List) return {'t': 'u8', 'v': base64.encode(value)};
  if (value is List) {
    return {
      't': 'arr',
      'v': [for (final item in value) encodeIdbValue(item)],
    };
  }
  if (value is Map) {
    final out = <String, Object?>{};
    for (final entry in value.entries) {
      final key = entry.key;
      if (key is! String) {
        throw ArgumentError.value(key, 'key', 'a map key is not text');
      }
      out[key] = encodeIdbValue(entry.value);
    }
    return {'t': 'map', 'v': out};
  }
  if (value is IdbBlob) {
    return {'t': 'blob', 'type': value.type, 'v': base64.encode(value.bytes)};
  }
  throw ArgumentError.value(
    value,
    'value',
    'a ${value.runtimeType} is not a type cellar stores',
  );
}

/// The value of the tagged form [json].
Object? decodeIdbValue(Object? json) {
  final map = _map(json, 'a tagged value');
  final tag = _string(map['t'], 'a tag');
  switch (tag) {
    case 'null':
      return null;
    case 'bool':
      return _bool(map['v'], 'a bool');
    case 'str':
      return _string(map['v'], 'a string');
    case 'num':
      final text = _string(map['v'], 'a number');
      final whole = int.tryParse(text);
      if (whole != null) return whole;
      final fraction = double.tryParse(text);
      if (fraction == null) {
        throw FormatException('not a number: "$text"');
      }
      return fraction;
    case 'u8':
      return Uint8List.fromList(base64.decode(_string(map['v'], 'bytes')));
    case 'arr':
      return [
        for (final item in _list(map['v'], 'an array')) decodeIdbValue(item),
      ];
    case 'map':
      final out = <String, Object?>{};
      for (final entry in _map(map['v'], 'a map').entries) {
        out[entry.key] = decodeIdbValue(entry.value);
      }
      return out;
    case 'blob':
      return IdbBlob(
        base64.decode(_string(map['v'], 'a blob')),
        _string(map['type'], 'a blob type'),
      );
    default:
      throw FormatException('unknown tag "$tag"');
  }
}

Object? _encodeKeyPath(Object? keyPath) {
  if (keyPath == null || keyPath is String) return keyPath;
  if (keyPath is List<String>) return keyPath;
  throw ArgumentError.value(keyPath, 'keyPath', 'not a key path');
}

Object? _decodeKeyPath(Object? json) {
  if (json == null || json is String) return json;
  if (json is List) {
    return [for (final item in json) _string(item, 'a key path part')];
  }
  throw FormatException('not a key path: $json');
}

List<Object?> _list(Object? json, String what) {
  if (json is List) return json;
  throw FormatException('$what is not a list');
}

Map<String, Object?> _map(Object? json, String what) {
  if (json is Map<String, Object?>) return json;
  if (json is Map) return json.cast<String, Object?>();
  throw FormatException('$what is not a map');
}

String _string(Object? json, String what) {
  if (json is String) return json;
  throw FormatException('$what is not text');
}

int _int(Object? json, String what) {
  if (json is int) return json;
  throw FormatException('$what is not a whole number');
}

bool _bool(Object? json, String what) {
  if (json is bool) return json;
  throw FormatException('$what is not a bool');
}
