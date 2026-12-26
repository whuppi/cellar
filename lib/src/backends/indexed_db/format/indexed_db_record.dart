/// The codec of one `objects` row of the IndexedDB store: every shape that
/// row ever had. It holds the stored field names, the weak etag of a row
/// with no `rev`, and every field the row does not know, kept on a rewrite.
library;

import 'package:cellar/src/backends/indexed_db/format/indexed_db_sizes.dart'
    show bodyPartSize;
import 'package:cellar/src/contract/errors.dart' show CorruptedObjectError;
import 'package:cellar/src/contract/list_page.dart' show unknownLastModified;
import 'package:cellar/src/format/record_check.dart';
import 'package:cellar/src/format/specs/indexed_db/format_2_0.dart'
    show indexedDbObjectsRow2_0;
import 'package:cellar/src/foundation/instants.dart';

/// One `objects` row as the current store reads it.
final class IndexedDbObjectRecord {
  /// Builds one parsed objects row.
  const IndexedDbObjectRecord({
    required this.key,
    required this.size,
    required this.etag,
    required this.rev,
    required this.contentType,
    required this.metadata,
    required this.writtenAt,
    required this.agedFrom,
    required this.generation,
    required this.lease,
    required this.partCount,
    required this.partSize,
    required this.crc32,
    this.carried = Carried.none,
  });

  /// The object's key.
  final String key;

  /// The body size in bytes.
  final int size;

  /// The etag: the row's `rev`, or the weak `t<writtenAt>` when it has none.
  final String etag;

  /// The row's `rev`, or null when it has none.
  final String? rev;

  /// The MIME type, or null.
  final String? contentType;

  /// The caller's metadata.
  final Map<String, String> metadata;

  /// The time the object was written.
  final DateTime writtenAt;

  /// The time the object's age counts from, or null.
  final DateTime? agedFrom;

  /// The generation of the object's parts.
  final String generation;

  /// The lease that guards the generation.
  final String lease;

  /// The number of parts.
  final int partCount;

  /// The size of every part but the last, in bytes.
  final int partSize;

  /// The checksum of the body, or null.
  final String? crc32;

  /// Fields of the row this build does not know, kept on a rewrite.
  final Carried carried;
}

final RegExp _crcText = RegExp(r'^[0-9a-f]{8}$');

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

/// The row's fields this build does not know, with whole numbers read as
/// integers: the row's own form, which the carried fields keep.
Carried _carriedOf(Map<Object?, Object?> raw) =>
    decodeRecord(indexedDbObjectsRow2_0, {
      for (final entry in raw.entries)
        if (entry.key is String)
          entry.key as String: _whole(entry.value) ?? entry.value,
    }).carried;

/// Parses one stored `objects` row at [key].
IndexedDbObjectRecord parseIndexedDbObjectRecord(String key, Object? raw) {
  if (raw is! Map) {
    throw CorruptedObjectError(key, cause: 'IndexedDB record is not an object');
  }
  final size = _whole(raw['size']);
  if (size == null) {
    throw CorruptedObjectError(key, cause: 'IndexedDB record missing size');
  }
  final writtenMs = _whole(raw['writtenAt']);
  final writtenAt = writtenMs == null ? null : instantOfMillis(writtenMs);
  if (writtenAt == null) {
    throw CorruptedObjectError(
      key,
      cause: 'IndexedDB record missing writtenAt — clear and rewrite.',
    );
  }
  final generationRaw = raw['generation'];
  if (generationRaw is! String) {
    throw CorruptedObjectError(
      key,
      cause: 'IndexedDB record missing generation',
    );
  }
  final partCount = _whole(raw['partCount']);
  if (partCount == null) {
    throw CorruptedObjectError(
      key,
      cause: 'IndexedDB record missing partCount',
    );
  }
  final lease = raw['lease'];
  if (lease is! String) {
    throw CorruptedObjectError(key, cause: 'IndexedDB record missing lease');
  }
  if (lease != generationRaw) {
    throw CorruptedObjectError(
      key,
      cause: 'IndexedDB record lease "$lease" is not its generation',
    );
  }
  final partSizeRaw = raw['partSize'];
  final partSize = partSizeRaw == null ? bodyPartSize : _whole(partSizeRaw);
  if (partSize == null || partSize < 1) {
    throw CorruptedObjectError(
      key,
      cause: 'IndexedDB record partSize is not a whole number of 1 or more',
    );
  }
  final ct = raw['contentType'];
  final contentType = ct is String ? ct : null;
  final metadata = <String, String>{};
  final meta = raw['metadata'];
  if (meta is Map) {
    for (final MapEntry(key: name, :value) in meta.entries) {
      if (name is! String || value is! String) {
        throw CorruptedObjectError(
          key,
          cause: 'IndexedDB record has metadata that is not text',
        );
      }
      metadata[name] = value;
    }
  }
  final agedFromRaw = _whole(raw['agedFrom']);
  final agedFrom = agedFromRaw == null ? null : instantOfMicros(agedFromRaw);
  final crcRaw = raw['crc32'];
  final crc32 = crcRaw is String && _crcText.hasMatch(crcRaw) ? crcRaw : null;
  final revRaw = raw['rev'];
  final etag = revRaw is String ? revRaw : 't$writtenMs';
  return IndexedDbObjectRecord(
    key: key,
    size: size,
    etag: etag,
    rev: revRaw is String ? revRaw : null,
    contentType: contentType,
    metadata: metadata,
    writtenAt: writtenAt,
    agedFrom: agedFrom,
    generation: generationRaw,
    lease: lease,
    partCount: partCount,
    partSize: partSize,
    crc32: crc32,
    carried: _carriedOf(raw),
  );
}

/// Encodes one `objects` row; the [carried] fields are written with it.
Map<String, Object?> encodeIndexedDbObjectRecord({
  required int size,
  required String? rev,
  required String? contentType,
  required Map<String, String> metadata,
  required DateTime writtenAt,
  required DateTime? agedFrom,
  required String generation,
  required String lease,
  required int partCount,
  required String? crc32,
  Carried carried = Carried.none,
}) => buildRecord(indexedDbObjectsRow2_0, {
  'size': size,
  if (rev != null) 'rev': rev,
  'contentType': contentType,
  'metadata': metadata.map((k, v) => MapEntry(k, v)),
  'writtenAt': writtenAt.toUtc().millisecondsSinceEpoch,
  'agedFrom': agedFrom?.toUtc().microsecondsSinceEpoch,
  'generation': generation,
  'lease': lease,
  'partCount': partCount,
  'crc32': crc32,
}, carried: carried).map;

/// Rewrites a parsed objects row, keeping its fields and its unknown fields.
Map<String, Object?> rewriteIndexedDbObjectRecord(
  IndexedDbObjectRecord record,
) => encodeIndexedDbObjectRecord(
  size: record.size,
  rev: record.rev,
  contentType: record.contentType,
  metadata: record.metadata,
  writtenAt: record.writtenAt,
  agedFrom: record.agedFrom,
  generation: record.generation,
  lease: record.lease,
  partCount: record.partCount,
  crc32: record.crc32,
  carried: record.carried,
);

/// What stands at a key: a row that was read, or a damaged one with what is
/// still readable of it.
final class StandingObjectRow {
  /// The row [raw] of [key].
  factory StandingObjectRow.of(String key, Object? raw) {
    try {
      final record = parseIndexedDbObjectRecord(key, raw);
      return StandingObjectRow._(
        record,
        null,
        size: record.size,
        writtenAt: record.writtenAt,
        generation: record.generation,
      );
    } on CorruptedObjectError catch (error) {
      final fields = raw is Map ? raw : const <Object?, Object?>{};
      final size = _whole(fields['size']) ?? 0;
      final writtenMs = _whole(fields['writtenAt']);
      return StandingObjectRow._(
        null,
        error,
        size: size > 0 ? size : 0,
        writtenAt: writtenMs == null
            ? unknownLastModified
            : instantOfMillis(writtenMs) ?? unknownLastModified,
        generation: indexedDbObjectRecordGeneration(raw),
      );
    }
  }

  const StandingObjectRow._(
    this._record,
    this._damage, {
    required this.size,
    required this.writtenAt,
    required this.generation,
  });

  final IndexedDbObjectRecord? _record;
  final CorruptedObjectError? _damage;

  /// The bytes of the body, 0 when the row does not tell.
  final int size;

  /// When the body was written, [unknownLastModified] when the row does not
  /// tell.
  final DateTime writtenAt;

  /// The generation of its parts, null when the row does not tell.
  final String? generation;

  /// The record when it can be read, else null.
  IndexedDbObjectRecord? get readable => _record;

  /// The record, or the error that says why it cannot be read.
  IndexedDbObjectRecord get whole => _record ?? (throw _damage!);
}

/// The generation string of a raw objects row, or null when it has none.
String? indexedDbObjectRecordGeneration(Object? raw) {
  if (raw is! Map) return null;
  final value = raw['generation'];
  return value is String ? value : null;
}
