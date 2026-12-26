/// The part-store format number, mark codec and refusals.
///
/// The format mark is a reserved record holding a JSON map: `v` is the layout
/// version, `minor` is the highest minor a build wrote into it, and `born` is
/// the format the store was created at (absent means 1; written once and never
/// rewritten). Unknown fields are kept on a rewrite. A record's own `v` is
/// checked against the same number.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:cellar/src/contract/errors.dart'
    show CorruptedRecordError, IncompatibleStoreError;
import 'package:cellar/src/format/mark_law.dart' show buildMinorOf, gateRefusal;
import 'package:cellar/src/format/record_check.dart';
import 'package:cellar/src/format/specs/part_store/format_1_0.dart'
    show partStoreFormatMark1_0;
import 'package:cellar/src/foundation/stored_json.dart';

/// The format version this engine writes in its store's format mark and in
/// each record.
const int partStoreFormatVersion = 1;

/// The reserved record key of the engine's format mark. No object key can
/// begin with a dot, so no caller can name it.
const String partStoreFormatMarkKey = '.cellar/format';

const String _versionField = 'v';
const String _bornField = 'born';
const String _minorField = 'minor';
const String _writerField = 'writer';
const String _readerField = 'reader';

/// One part-store format mark as read from the record space.
final class PartStoreFormatMark {
  /// Builds a read mark.
  const PartStoreFormatMark({
    required this.version,
    required this.born,
    required this.minor,
    required this.writer,
    required this.reader,
    required this.carried,
  });

  /// The layout version the mark states.
  final int version;

  /// The format the store was born at; 1 when the mark lacks it.
  final int born;

  /// The highest minor a build wrote into the mark; 0 when the mark lacks it.
  final int minor;

  /// The lowest minor that may change the store; 0 when the mark lacks it.
  final int writer;

  /// The lowest minor that may use the store; 0 when the mark lacks it.
  final int reader;

  /// Fields of the mark this build does not know, kept on a rewrite.
  final Carried carried;
}

/// Decodes the format mark record's bytes at [key]. A mark whose minor is
/// present and not a whole number of 0 or more throws [CorruptedRecordError],
/// as a mark whose version is not.
PartStoreFormatMark decodePartStoreFormatMark(
  List<int> bytes, {
  String key = partStoreFormatMarkKey,
}) {
  final Map<String, Object?> raw;
  try {
    final decoded = decodeStoredJson(bytes);
    if (decoded is! Map) throw const FormatException('not a map');
    raw = decoded.cast<String, Object?>();
  } on FormatException catch (error) {
    throw CorruptedRecordError(key, cause: error);
  }
  final version = raw[_versionField];
  if (version is! int || version < 1) {
    throw CorruptedRecordError(key, cause: 'the format mark has no version');
  }
  final minor = raw[_minorField];
  if (minor != null && (minor is! int || minor < 0)) {
    throw CorruptedRecordError(
      key,
      cause:
          'the format mark has a minor that is not a whole number of 0 or more',
    );
  }
  refuseNewerPartStoreMark(version: version, key: key);
  final born = raw[_bornField];
  return PartStoreFormatMark(
    version: version,
    born: born is int && born >= 1 ? born : 1,
    minor: minor is int ? minor : 0,
    writer: _lowestMinor(raw, _writerField, key),
    reader: _lowestMinor(raw, _readerField, key),
    carried: decodeRecord(partStoreFormatMark1_0, raw).carried,
  );
}

int _lowestMinor(Map<String, Object?> raw, String field, String key) {
  final value = raw[field];
  if (value == null) return 0;
  if (value is! int || value < 0) {
    throw CorruptedRecordError(
      key,
      cause:
          'the format mark has a $field that is not a whole number of 0 or more',
    );
  }
  return value;
}

/// Refuses a format mark newer than this build knows.
void refuseNewerPartStoreMark({required int version, required String key}) {
  if (version > partStoreFormatVersion) {
    throw IncompatibleStoreError(
      key: key,
      found: version,
      opensOldest: 1,
      opensNewest: partStoreFormatVersion,
    );
  }
}

/// The refusal of a store whose mark names a minor this build may not use or
/// change: [readable] is true when the build may still read the store, and
/// [requiredMinor] is the minor the mark's gate asks for.
IncompatibleStoreError refusePartStoreMinor({
  required bool readable,
  required int requiredMinor,
}) => gateRefusal(
  owner: 'part_store',
  key: partStoreFormatMarkKey,
  major: partStoreFormatVersion,
  oldestMajor: 1,
  requiredMinor: requiredMinor,
  readable: readable,
);

/// Refuses a record whose version is newer than this build knows.
void refuseNewerPartStoreRecord(String key, Object? version) {
  if (version is int && version > partStoreFormatVersion) {
    throw IncompatibleStoreError(
      key: key,
      found: version,
      opensOldest: 1,
      opensNewest: partStoreFormatVersion,
    );
  }
}

/// Encodes the format mark. A present [existing] mark keeps its `born` and
/// unknown fields, and its minor when that is higher than this build's; a new
/// mark takes [born], or the current format.
Uint8List encodePartStoreFormatMark({
  PartStoreFormatMark? existing,
  int? born,
}) {
  final chosenBorn = existing != null
      ? existing.born
      : (born ?? partStoreFormatVersion);
  final buildMinor = buildMinorOf('part_store');
  final storeMinor = existing?.minor ?? 0;
  final map = buildRecord(partStoreFormatMark1_0, {
    _versionField: partStoreFormatVersion,
    _bornField: chosenBorn,
    _minorField: storeMinor > buildMinor ? storeMinor : buildMinor,
  }, carried: existing?.carried ?? Carried.none);
  return Uint8List.fromList(utf8.encode(jsonEncode(map.map)));
}
