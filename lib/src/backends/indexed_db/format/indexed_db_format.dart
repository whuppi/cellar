/// The IndexedDB store's format number, mark codec and refusals.
///
/// The mark is the `format` row of the reserved store: `v` is the layout
/// version, `born` is the format the store was created at (absent means 1;
/// written once and never rewritten), `writer` is the newest cellar version
/// that wrote the store, and every other field is kept on a rewrite.
library;

import 'package:cellar/src/core/errors.dart' show IncompatibleStoreError;

/// The store layout version this code reads and writes, the map at the
/// reserved store's `format` row. It rises only in the release that first
/// writes a layout a build one release back cannot read.
const int indexedDbFormatVersion = 2;

const String _versionField = 'v';
const String _bornField = 'born';
const String _writerField = 'writer';

/// One IndexedDB format mark as read from the reserved row.
final class IndexedDbFormatMark {
  /// Builds a read mark.
  const IndexedDbFormatMark({
    required this.version,
    required this.born,
    required this.writer,
    required this.extra,
  });

  /// The layout version the mark states.
  final int version;

  /// The format the store was born at; 1 when the mark lacks it.
  final int born;

  /// The newest cellar version that wrote the store, or null.
  final String? writer;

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

/// Reads a stored mark map. Answers null when the map has no readable
/// version; refuses a version newer than this build at [key].
IndexedDbFormatMark? readIndexedDbFormatMark(
  Object? raw, {
  required String key,
}) {
  if (raw is! Map) return null;
  final version = _whole(raw[_versionField]);
  if (version == null || version < 1) return null;
  if (version > indexedDbFormatVersion) {
    throw IncompatibleStoreError(
      key: key,
      found: version,
      opensOldest: 1,
      opensNewest: indexedDbFormatVersion,
    );
  }
  final writer = raw[_writerField];
  final born = _whole(raw[_bornField]);
  return IndexedDbFormatMark(
    version: version,
    born: born != null && born >= 1 ? born : 1,
    writer: writer is String ? writer : null,
    extra: {
      for (final entry in raw.entries)
        if (entry.key != _versionField &&
            entry.key != _bornField &&
            entry.key != _writerField)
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

/// Encodes the mark row for writing: this build's version, [born], [writer],
/// and every unknown field of the existing mark.
Map<String, Object?> encodeIndexedDbFormatMark({
  required int born,
  required String writer,
  Map<String, Object?> extra = const {},
}) => {
  ...extra,
  _versionField: indexedDbFormatVersion,
  _bornField: born,
  _writerField: writer,
};
