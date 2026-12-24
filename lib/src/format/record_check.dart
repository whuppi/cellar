/// Holds a record cellar builds or reads to its format spec: every encoder
/// builds its map through [buildRecord], so a field its spec lacks cannot be
/// written, and every decoder splits a stored map with [decodeRecord], so the
/// fields this build does not know are carried, never mixed into the known
/// ones. A nested record is built first and given to its outer record as a
/// [BuiltRecord], and decoded first into a nested [DecodedRecord].
library;

import 'package:cellar/src/format/spec_types.dart';

/// A bug in cellar, not a user's problem: an encoder tried to write a record
/// its spec does not allow. Thrown before any byte is written.
final class FormatSpecViolation extends Error {
  /// A violation of [record] with [problems], one per line of the text form.
  FormatSpecViolation(this.record, this.problems);

  /// The record's name, as its spec names it.
  final String record;

  /// What is wrong with the record, in the words of [recordProblems].
  final List<String> problems;

  @override
  String toString() => [
    'FormatSpecViolation: $record cannot be written:',
    for (final problem in problems) '  $problem',
  ].join('\n');
}

/// The fields of a stored record that the spec of this build does not list.
/// Only [decodeRecord] makes one, so a decoded record's unknown fields always
/// come from the file, never from a map an encoder typed by hand.
final class Carried {
  const Carried._(this.fields);

  /// The unknown fields, unmodifiable.
  final Map<String, Object?> fields;

  /// No unknown fields: what every path that builds a new record passes.
  static const Carried none = Carried._(<String, Object?>{});
}

/// One record as it was stored: the values of the fields its spec lists, its
/// unknown fields, and each nested record decoded the same way.
final class DecodedRecord {
  const DecodedRecord._(this.known, this.carried, this._nested);

  /// The stored values of the fields the spec lists. A nested record's value
  /// is its raw map; [nested] gives it decoded.
  final Map<String, Object?> known;

  /// The fields the spec does not list.
  final Carried carried;

  final Map<String, DecodedRecord> _nested;

  /// The nested record stored in [field], or null when the field holds no map.
  DecodedRecord? nested(String field) => _nested[field];
}

/// Splits [raw], a decoded map, into the fields [spec] lists and the rest, and
/// does the same for each nested record the spec names.
DecodedRecord decodeRecord(RecordSpec spec, Map<Object?, Object?> raw) {
  final fields = {for (final field in spec.fields) field.name: field};
  final known = <String, Object?>{};
  final carried = <String, Object?>{};
  final nested = <String, DecodedRecord>{};
  for (final entry in raw.entries) {
    final key = entry.key as String;
    final field = fields[key];
    if (field == null) {
      carried[key] = entry.value;
      continue;
    }
    known[key] = entry.value;
    final nestedSpec = field.record;
    final value = entry.value;
    if (nestedSpec != null && value is Map) {
      nested[key] = decodeRecord(nestedSpec, value);
    }
  }
  return DecodedRecord._(
    Map.unmodifiable(known),
    Carried._(Map.unmodifiable(carried)),
    Map.unmodifiable(nested),
  );
}

/// A record built and checked against its spec: its JSON map, and the spec it
/// was built with. Only [buildRecord] makes one. A nested record field takes
/// one, built with exactly the spec the field names.
final class BuiltRecord {
  const BuiltRecord._(this.spec, this.map);

  /// The spec the record was built with.
  final RecordSpec spec;

  /// The record as its JSON map; a nested record is its own map here.
  final Map<String, Object?> map;
}

/// The record [fields] as [spec] allows it, with [carried]'s unknown fields
/// kept beside them: carried first unless the spec sets `carriedLast`. A nested
/// record field takes a [BuiltRecord] built with the spec the field names; that
/// record was checked when it was built, so this build does not look inside it
/// again. Throws [FormatSpecViolation] on any other problem, including a raw
/// map given for a nested field and a carried name that is one of the spec's
/// fields.
BuiltRecord buildRecord(
  RecordSpec spec,
  Map<String, Object?> fields, {
  Carried carried = Carried.none,
}) {
  final nestedSpecs = {
    for (final field in spec.fields)
      if (field.record case final nestedSpec?) field.name: nestedSpec,
  };
  final problems = <String>[];
  final plain = <String, Object?>{};
  for (final entry in fields.entries) {
    final value = entry.value;
    final nestedSpec = nestedSpecs[entry.key];
    if (value is BuiltRecord) {
      if (nestedSpec == null || !identical(value.spec, nestedSpec)) {
        problems.add(
          '${spec.name}.${entry.key} holds a record built with another spec',
        );
      }
      plain[entry.key] = value.map;
    } else {
      if (nestedSpec != null && value is Map) {
        problems.add(
          '${spec.name}.${entry.key} is a nested record: give it built with '
          'its spec, not as a map',
        );
      }
      plain[entry.key] = value;
    }
  }
  problems.addAll(_problemsOf(spec, plain, checkNested: false));
  if (problems.isNotEmpty) {
    throw FormatSpecViolation(spec.name, problems);
  }
  final names = {for (final field in spec.fields) field.name};
  final clashes = [
    for (final key in carried.fields.keys)
      if (names.contains(key)) key,
  ];
  if (clashes.isNotEmpty) {
    throw FormatSpecViolation(spec.name, [
      for (final key in clashes)
        '${spec.name}: carried field $key is a field of the spec',
    ]);
  }
  final map = spec.carriedLast
      ? {...plain, ...carried.fields}
      : {...carried.fields, ...plain};
  return BuiltRecord._(spec, Map.unmodifiable(map));
}

/// The problems of [value] against [spec], one per line. A value that is not
/// a map, a required field that is absent, a field the spec does not list, a
/// type the field does not allow, a string that does not match its pattern,
/// and the problems of a nested record, prefixed with the field's name.
List<String> recordProblems(RecordSpec spec, Object? value) =>
    _problemsOf(spec, value, checkNested: true);

List<String> _problemsOf(
  RecordSpec spec,
  Object? value, {
  required bool checkNested,
}) {
  if (value is! Map) return ['${spec.name} is not a map'];
  final problems = <String>[];
  final known = {for (final field in spec.fields) field.name};
  for (final field in spec.fields) {
    if (field.presence == Presence.required && !value.containsKey(field.name)) {
      problems.add('${spec.name}: required field ${field.name} is absent');
    }
  }
  for (final key in value.keys) {
    if (!known.contains(key)) {
      problems.add('${spec.name}: field $key is not in the spec');
    }
  }
  for (final field in spec.fields) {
    if (!value.containsKey(field.name)) continue;
    problems.addAll(
      _fieldProblems(spec.name, field, value[field.name], checkNested),
    );
  }
  return problems;
}

List<String> _fieldProblems(
  String where,
  FieldSpec field,
  Object? value,
  bool checkNested,
) {
  final problems = <String>[];
  final type = _typeOf(value);
  if (type == null) {
    problems.add(
      '$where.${field.name} holds a value of no JSON type this spec knows',
    );
    return problems;
  }
  if (!field.types.contains(type)) {
    problems.add(
      '$where.${field.name} is ${type.name}, and the spec allows '
      '${field.types.map((t) => t.name).join(', ')}',
    );
  }
  final pattern = field.pattern;
  if (pattern != null && value is String && !_fullMatch(pattern, value)) {
    problems.add('$where.${field.name} does not match $pattern');
  }
  final nested = field.record;
  if (checkNested && nested != null && value is Map) {
    for (final line in _problemsOf(nested, value, checkNested: true)) {
      problems.add('${field.name}.$line');
    }
  }
  return problems;
}

/// The JSON type of [value]. A number is an integer when it is finite, whole
/// and within 2^53, whichever compiler holds it: dart2wasm reads a JS number
/// back as a double, and dart2js answers `is int` for any whole double, so the
/// range is checked before any `int` test. A number that is not whole, not
/// finite, or past 2^53 has no JSON type this spec knows.
JsonType? _typeOf(Object? value) => switch (value) {
  null => JsonType.nullValue,
  num n when n.isFinite && n.abs() <= 9007199254740992 && n == n.truncate() =>
    JsonType.integer,
  num() => null,
  String() => JsonType.string,
  bool() => JsonType.boolean,
  Map() => JsonType.object,
  _ => null,
};

bool _fullMatch(String pattern, String text) {
  final match = RegExp(pattern).firstMatch(text);
  return match != null && match.start == 0 && match.end == text.length;
}
