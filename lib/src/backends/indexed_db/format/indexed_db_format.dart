/// The IndexedDB store's format number, mark codec and refusals.
///
/// The mark is the `format` row of the reserved store: `v` is the layout
/// version, `born` is the format the store was created at (absent means 1;
/// written once and never rewritten), and every other field is kept on a
/// rewrite.
library;

import 'package:cellar/src/core/errors.dart'
    show CorruptedMetadataError, IncompatibleStoreError;

/// The store layout version this code reads and writes, the map at the
/// reserved store's `format` row. It rises only in the release that first
/// writes a layout a build one release back cannot read.
const int indexedDbFormatVersion = 2;

const String _versionField = 'v';
const String _bornField = 'born';

/// One IndexedDB format mark as read from the reserved row.
final class IndexedDbFormatMark {
  /// Builds a read mark.
  const IndexedDbFormatMark({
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

/// Reads a stored mark map. A map with no whole version of 1 or more, or a
/// value that is not a map, throws [CorruptedMetadataError] at [key]: no build
/// wrote such a row. A version newer than this build refuses.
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
  final born = _whole(raw[_bornField]);
  return IndexedDbFormatMark(
    version: version,
    born: born != null && born >= 1 ? born : 1,
    extra: {
      for (final entry in raw.entries)
        if (entry.key != _versionField && entry.key != _bornField)
          entry.key.toString(): entry.value,
    },
  );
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

/// Encodes the mark row for writing: this build's version, [born], and every
/// unknown field of the existing mark.
Map<String, Object?> encodeIndexedDbFormatMark({
  required int born,
  Map<String, Object?> extra = const {},
}) => {...extra, _versionField: indexedDbFormatVersion, _bornField: born};
