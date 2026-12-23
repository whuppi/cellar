// Reads tool/formats.yaml, the one format table every format guard reads.
// It runs no test itself.
library;

import 'dart:io';

import 'package:yaml/yaml.dart';

/// The constant holding an owner's current format number.
class FormatConstant {
  const FormatConstant({required this.file, required this.name});

  final String file;
  final String name;
}

/// One owner's IncompatibleStoreError site and the number it reads.
class RefusalSite {
  const RefusalSite({required this.file, required this.reads});

  final String file;
  final String reads;
}

/// An owner of stored bytes and a format number.
class FormatOwner {
  const FormatOwner({
    required this.name,
    this.born,
    this.constant,
    this.refusal,
    this.ladder,
  });

  final String name;

  /// The field name carrying the format a store was born at, or null when
  /// the owner has no mark.
  final String? born;
  final FormatConstant? constant;
  final RefusalSite? refusal;

  /// The one file allowed to import this owner's from_N files, or null when
  /// the owner has no reader.
  final String? ladder;
}

/// One row of the table: one format of one owner.
class FormatRow {
  const FormatRow({
    required this.owner,
    required this.number,
    required this.tags,
    required this.mark,
    required this.reason,
    required this.reader,
    required this.fixtures,
    required this.allowedImports,
    required this.stillCurrent,
    this.schema,
    this.stores = const [],
  });

  final String owner;
  final int number;

  /// For an indexed_db format, the schema its major opens at; null for every
  /// other owner.
  final int? schema;

  /// For an indexed_db format, the stores its schema holds, by name; empty for
  /// every other owner.
  final List<String> stores;

  /// The release tag whose real code writes each minor of this format, by
  /// minor number: empty while no release tag holds a minor.
  final Map<int, String> tags;
  final String mark;
  final String reason;
  final String? reader;
  final List<String> fixtures;
  final List<String> allowedImports;

  /// Words in this row's from_N/*_names.dart that current code and this old
  /// layout both spell, so the wall-2 literal scan allows them.
  final List<String> stillCurrent;
}

/// tool/formats.yaml as typed values.
class FormatsTable {
  const FormatsTable({
    required this.owners,
    required this.formats,
    required this.refusals,
  });

  final List<FormatOwner> owners;
  final List<FormatRow> formats;
  final List<RefusalSite> refusals;

  FormatOwner ownerOf(String name) =>
      owners.firstWhere((owner) => owner.name == name);

  List<FormatRow> rowsOf(String owner) => [
    for (final row in formats)
      if (row.owner == owner) row,
  ];
}

Object? _plain(Object? value) => switch (value) {
  YamlMap() => {
    for (final entry in value.entries)
      entry.key.toString(): _plain(entry.value),
  },
  YamlList() => [for (final item in value) _plain(item)],
  _ => value,
};

Map<String, Object?> _map(Object? value, String where) {
  if (value is Map<String, Object?>) return value;
  throw FormatException('$where must be a map, got ${value.runtimeType}');
}

List<Object?> _list(Object? value, String where) {
  if (value is List<Object?>) return value;
  throw FormatException('$where must be a list, got ${value.runtimeType}');
}

void _onlyKeys(Map<String, Object?> map, Set<String> allowed, String where) {
  final extra = map.keys.toSet().difference(allowed);
  if (extra.isNotEmpty) {
    throw FormatException('$where has unknown keys: ${extra.join(', ')}');
  }
}

String _string(Object? value, String where) {
  if (value is String && value.isNotEmpty) return value;
  throw FormatException('$where must be a non-empty string');
}

/// A map of minor number (a key of text, as the YAML gives it) to a tag name.
Map<int, String> _tags(Object? value, String where) {
  final map = _map(value, where);
  return {
    for (final entry in map.entries)
      () {
        final minor = int.tryParse(entry.key);
        if (minor == null || minor < 0) {
          throw FormatException('$where: ${entry.key} is not a minor number');
        }
        return minor;
      }(): _string(
        entry.value,
        '$where.${entry.key}',
      ),
  };
}

String? _nullableString(Object? value, String where) {
  if (value == null) return null;
  if (value is String && value.isNotEmpty) return value;
  throw FormatException('$where must be a non-empty string or null');
}

String _text(Object? value, String where) {
  if (value is String) return value;
  throw FormatException('$where must be a string');
}

List<String> _strings(Object? value, String where) => [
  for (final (i, item) in _list(value, where).indexed)
    _string(item, '$where[$i]'),
];

FormatConstant? _constant(Object? value, String where) {
  if (value == null) return null;
  final map = _map(value, where);
  _onlyKeys(map, const {'file', 'name'}, where);
  return FormatConstant(
    file: _string(map['file'], '$where.file'),
    name: _string(map['name'], '$where.name'),
  );
}

RefusalSite? _refusal(Object? value, String where) {
  if (value == null) return null;
  final map = _map(value, where);
  _onlyKeys(map, const {'file', 'reads'}, where);
  return RefusalSite(
    file: _string(map['file'], '$where.file'),
    reads: _string(map['reads'], '$where.reads'),
  );
}

FormatOwner _owner(String name, Object? value) {
  final where = 'owners.$name';
  final map = _map(value, where);
  _onlyKeys(map, const {'born', 'constant', 'refusal', 'ladder'}, where);
  return FormatOwner(
    name: name,
    born: _nullableString(map['born'], '$where.born'),
    constant: _constant(map['constant'], '$where.constant'),
    refusal: _refusal(map['refusal'], '$where.refusal'),
    ladder: _nullableString(map['ladder'], '$where.ladder'),
  );
}

FormatRow _row(Object? value, int index) {
  final where = 'formats[$index]';
  final map = _map(value, where);
  _onlyKeys(map, const {
    'owner',
    'number',
    'tags',
    'mark',
    'reason',
    'reader',
    'fixtures',
    'allowed_imports',
    'still_current',
    'schema',
    'stores',
  }, where);
  final number = map['number'];
  if (number is! int) throw FormatException('$where.number must be an int');
  if (!map.containsKey('tags')) {
    throw FormatException('$where.tags is required: a map of minor to tag');
  }
  final schema = map['schema'];
  if (schema != null && schema is! int) {
    throw FormatException('$where.schema must be an int, or absent');
  }
  return FormatRow(
    owner: _string(map['owner'], '$where.owner'),
    number: number,
    tags: _tags(map['tags'], '$where.tags'),
    schema: schema as int?,
    stores: map.containsKey('stores')
        ? _strings(map['stores'], '$where.stores')
        : const [],
    mark: _string(map['mark'], '$where.mark'),
    reason: _text(map['reason'], '$where.reason'),
    reader: _nullableString(map['reader'], '$where.reader'),
    fixtures: _strings(map['fixtures'], '$where.fixtures'),
    allowedImports: _strings(map['allowed_imports'], '$where.allowed_imports'),
    stillCurrent: map.containsKey('still_current')
        ? _strings(map['still_current'], '$where.still_current')
        : const [],
  );
}

/// Reads [path], tool/formats.yaml by default.
FormatsTable loadFormatsTable([String path = 'tool/formats.yaml']) {
  final raw = _map(_plain(loadYaml(File(path).readAsStringSync())), path);
  _onlyKeys(raw, const {'owners', 'formats', 'refusals'}, path);
  final ownersMap = _map(raw['owners'], '$path owners');
  final owners = [
    for (final entry in ownersMap.entries) _owner(entry.key, entry.value),
  ];
  final formats = [
    for (final (i, row) in _list(raw['formats'], '$path formats').indexed)
      _row(row, i),
  ];
  final refusals = [
    for (final (i, refusal) in _list(raw['refusals'], '$path refusals').indexed)
      () {
        final site = _refusal(refusal, '$path refusals[$i]');
        if (site == null) {
          throw FormatException('$path refusals[$i] must not be null');
        }
        return site;
      }(),
  ];
  final table = FormatsTable(
    owners: owners,
    formats: formats,
    refusals: refusals,
  );
  final names = {for (final owner in owners) owner.name};
  for (final row in formats) {
    if (!names.contains(row.owner)) {
      throw FormatException(
        'formats row names owner "${row.owner}", which owners does not list',
      );
    }
  }
  return table;
}
