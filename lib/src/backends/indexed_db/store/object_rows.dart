import 'dart:js_interop';

import 'package:cellar/src/backends/indexed_db/format/indexed_db_record.dart';
import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/contract/object_info.dart';
import 'package:cellar/src/format/record_check.dart';

/// One object's record, parsed from the `objects` store.
typedef ParsedRecord = IndexedDbObjectRecord;

/// What stands at a key of the `objects` store, damaged or not.
typedef StandingRow = StandingObjectRow;

/// One `objects` row: built, parsed, and what a caller sees of it. It touches
/// no database.
final class ObjectRows {
  /// Made once by the backend, after the parts it works with.
  ObjectRows();

  /// The row of an object.
  JSObject build({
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
  }) =>
      encodeIndexedDbObjectRecord(
            size: size,
            rev: rev,
            contentType: contentType,
            metadata: metadata,
            writtenAt: writtenAt,
            agedFrom: agedFrom,
            generation: generation,
            lease: lease,
            partCount: partCount,
            crc32: crc32,
            carried: carried,
          ).jsify()
          as JSObject;

  /// The row [raw] of [key], checked.
  ParsedRecord parse(String key, JSAny raw) =>
      parseIndexedDbObjectRecord(key, raw.dartify());

  /// What stands at [key] as the row [raw], damaged or not: a change that needs
  /// nothing of the old row removes or replaces a damaged one.
  StandingRow standing(String key, JSAny raw) =>
      StandingObjectRow.of(key, raw.dartify());

  /// What a caller sees of [record].
  ObjectInfo infoOf(ParsedRecord record) => ObjectInfo(
    key: record.key,
    size: record.size,
    storedBytes: record.size,
    contentType: record.contentType,
    metadata: record.metadata,
    lastModified: record.writtenAt,
    encrypted: false,
    etag: record.etag,
    agedFrom: record.agedFrom,
  );

  /// Throws when the row there now does not meet the condition. An etag cannot
  /// be compared with a row that cannot be read: its error is thrown.
  void checkCondition(
    String key,
    StandingRow? current, {
    required bool ifAbsent,
    required String? ifMatch,
  }) {
    if (!ifAbsent && ifMatch == null) return;
    final actual = ifAbsent ? current?.readable?.etag : current?.whole.etag;
    if (ifAbsent ? current == null : actual == ifMatch) return;
    throw PreconditionFailedError(key, expected: ifMatch, actual: actual);
  }

  /// The rev of [record], or null for a row with none.
  String? revOf(ParsedRecord record) =>
      record.etag.startsWith('r') ? record.etag : null;

  /// The row of [record] with some of its fields changed.
  JSObject recordOfParsed(
    ParsedRecord record, {
    String? contentType,
    Map<String, String>? metadata,
    DateTime? agedFrom,
    required String? rev,
  }) => build(
    size: record.size,
    rev: rev,
    contentType: contentType ?? record.contentType,
    metadata: metadata ?? record.metadata,
    writtenAt: record.writtenAt,
    agedFrom: agedFrom ?? record.agedFrom,
    generation: record.generation,
    lease: record.lease,
    partCount: record.partCount,
    crc32: record.crc32,
    carried: record.carried,
  );
}
