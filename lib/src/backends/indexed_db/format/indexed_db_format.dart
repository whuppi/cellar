/// The IndexedDB store's format number, mark codec and refusals.
///
/// The mark is the `format` row of the reserved store: `v` is the layout
/// version, `minor` is the highest minor a build wrote into it, `born` is the
/// format the store was created at (absent means 1; written once and never
/// rewritten), and every other field is kept on a rewrite.
library;

import 'package:cellar/src/contract/errors.dart'
    show CorruptedMetadataError, IncompatibleStoreError;
import 'package:cellar/src/format/mark_law.dart'
    show buildMinorOf, readerField, writerField;
import 'package:cellar/src/format/record_check.dart';
import 'package:cellar/src/format/specs/indexed_db/format_2_0.dart'
    show indexedDbFormatMark2_0;

/// The store layout version this code reads and writes, the map at the
/// reserved store's `format` row. It rises only in the release that first
/// writes a layout a build one release back cannot read.
const int indexedDbFormatVersion = 2;

const String _versionField = 'v';
const String _bornField = 'born';
const String _minorField = 'minor';

/// One IndexedDB format mark as read from the reserved row.
final class IndexedDbFormatMark {
  /// Builds a read mark.
  const IndexedDbFormatMark({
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

int? _whole(Object? value) {
  if (value is double) {
    if (!value.isFinite) return null;
    if (value != value.truncateToDouble()) return null;
    if (value.abs() > 9007199254740992.0) return null;
    return value.toInt();
  }
  if (value is int) return value;
  return null;
}

/// Reads a stored mark map. A map with no whole version of 1 or more, a minor
/// that is present and not a whole number of 0 or more, or a value that is not
/// a map, throws [CorruptedMetadataError] at [key]: no build wrote such a row.
/// A version newer than this build refuses.
IndexedDbFormatMark readIndexedDbFormatMark(
  Object? raw, {
  required String key,
}) {
  if (raw is! Map) {
    throw CorruptedMetadataError(key, cause: 'the mark is not a map');
  }
  final version = _whole(raw[_versionField]);
  if (version == null || version < 1) {
    throw CorruptedMetadataError(
      key,
      cause: 'the mark has no whole version of 1 or more',
    );
  }
  if (version > indexedDbFormatVersion) {
    throw IncompatibleStoreError(
      key: key,
      found: version,
      opensOldest: 1,
      opensNewest: indexedDbFormatVersion,
    );
  }
  final minorRaw = raw[_minorField];
  final minor = minorRaw == null ? null : _whole(minorRaw);
  if (minorRaw != null && (minor == null || minor < 0)) {
    throw CorruptedMetadataError(
      key,
      cause: 'the mark has a minor that is not a whole number of 0 or more',
    );
  }
  final born = _whole(raw[_bornField]);
  return IndexedDbFormatMark(
    version: version,
    born: born != null && born >= 1 ? born : 1,
    minor: minor ?? 0,
    writer: _gateOf(raw, writerField, key),
    reader: _gateOf(raw, readerField, key),
    carried: decodeRecord(indexedDbFormatMark2_0, {
      for (final entry in raw.entries) entry.key.toString(): entry.value,
    }).carried,
  );
}

/// The gate field [name] of [raw]: a whole number of 0 or more, absent means 0.
/// A present value that is not one throws [CorruptedMetadataError].
int _gateOf(Map<dynamic, dynamic> raw, String name, String key) {
  final value = raw[name];
  if (value == null) return 0;
  final whole = _whole(value);
  if (whole == null || whole < 0) {
    throw CorruptedMetadataError(
      key,
      cause: 'the mark has a $name that is not a whole number of 0 or more',
    );
  }
  return whole;
}

/// The refusal for a database whose version is newer than this build knows.
IncompatibleStoreError newerIndexedDbSchemaError({
  required int found,
  required int opensNewest,
}) => IncompatibleStoreError(
  found: found,
  opensOldest: 1,
  opensNewest: opensNewest,
);

/// Encodes the mark row for writing: this build's version, [born], the [minor]
/// the caller computes (never below the store's own), and the carried fields
/// of the existing mark.
Map<String, Object?> encodeIndexedDbFormatMark({
  required int born,
  required int minor,
  Carried carried = Carried.none,
}) => buildRecord(indexedDbFormatMark2_0, {
  _versionField: indexedDbFormatVersion,
  _bornField: born,
  _minorField: minor,
}, carried: carried).map;

/// The minor a mark this build writes records, given the minor the store's own
/// mark holds: never below either.
int indexedDbMarkMinor(int storeMinor) {
  final build = buildMinorOf('indexed_db');
  return storeMinor > build ? storeMinor : build;
}
