/// The part-store format number, mark codec and refusals.
///
/// The format mark is a reserved record holding a JSON map: `v` is the
/// layout version and `born` is the format the store was created at (absent
/// means 1; written once and never rewritten). Unknown fields are kept on a
/// rewrite. A record's own `v` is checked against the same number.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:cellar/src/core/errors.dart'
    show CorruptedMetadataError, IncompatibleStoreError;

/// The format version this engine writes in its store's format mark and in
/// each record.
const int partStoreFormatVersion = 1;

/// The reserved record key of the engine's format mark. No object key can
/// begin with a dot, so no caller can name it.
const String partStoreFormatMarkKey = '.cellar/format';

const String _versionField = 'v';
const String _bornField = 'born';

/// One part-store format mark as read from the record space.
final class PartStoreFormatMark {
  /// Builds a read mark.
  const PartStoreFormatMark({
    required this.version,
    required this.born,
    required this.extra,
  });

  /// The layout version the mark states.
  final int version;

  /// The format the store was born at; 1 when the mark lacks it.
  final int born;

  /// Fields of the mark this build does not know, kept on a rewrite.
  final Map<String, Object?> extra;
}

/// Decodes the format mark record's bytes at [key].
PartStoreFormatMark decodePartStoreFormatMark(
  List<int> bytes, {
  String key = partStoreFormatMarkKey,
}) {
  final Map<String, Object?> raw;
  try {
    final decoded = jsonDecode(utf8.decode(bytes));
    if (decoded is! Map) throw const FormatException('not a map');
    raw = decoded.cast<String, Object?>();
  } on FormatException catch (error) {
    throw CorruptedMetadataError(key, cause: error);
  }
  final version = raw[_versionField];
  if (version is! int || version < 1) {
    throw CorruptedMetadataError(key, cause: 'the format mark has no version');
  }
  refuseNewerPartStoreMark(version: version, key: key);
  final born = raw[_bornField];
  return PartStoreFormatMark(
    version: version,
    born: born is int && born >= 1 ? born : 1,
    extra: {
      for (final entry in raw.entries)
        if (entry.key != _versionField && entry.key != _bornField)
          entry.key: entry.value,
    },
  );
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
/// unknown fields; a new mark takes [born], or the current format.
Uint8List encodePartStoreFormatMark({
  PartStoreFormatMark? existing,
  int? born,
}) {
  final chosenBorn = existing != null
      ? existing.born
      : (born ?? partStoreFormatVersion);
  final map = <String, Object?>{
    if (existing != null) ...existing.extra,
    _versionField: partStoreFormatVersion,
    _bornField: chosenBorn,
  };
  return Uint8List.fromList(utf8.encode(jsonEncode(map)));
}
