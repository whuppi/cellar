import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:cellar/src/backends/part_store/format/part_store_format.dart';
import 'package:cellar/src/backends/part_store/part_store.dart';
import 'package:cellar/src/backends/part_store/spec_checked_part_store.dart';
import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/contract/list_page.dart'
    show isUnreadableInfo, unknownLastModified;
import 'package:cellar/src/contract/object_info.dart';
import 'package:cellar/src/contract/write_options.dart';
import 'package:cellar/src/format/record_check.dart';
import 'package:cellar/src/format/specs/encryption/format_2_0.dart'
    show encryptedObjectMetadata2_0;
import 'package:cellar/src/format/specs/part_store/format_1_0.dart'
    show partStoreObjectRecord1_0;
import 'package:cellar/src/foundation/clock.dart';
import 'package:cellar/src/foundation/crc32.dart';
import 'package:cellar/src/foundation/instants.dart';
import 'package:cellar/src/foundation/stored_json.dart';
import 'package:cellar/src/rules/encryption_asked.dart';
import 'package:cellar/src/rules/error_rekeying.dart';
import 'package:cellar/src/rules/key_validation.dart';
import 'package:cellar/src/rules/reserved_metadata.dart'
    show metaSeal, metaSealLongestValue;
import 'package:cellar/src/rules/write_conditions.dart';

const String _fVersion = 'v';

/// The record's rev.
const String fRev = 'rev';
const String _fGeneration = 'generation';
const String _fPartCount = 'partCount';
const String _fPartSize = 'partSize';
const String _fSize = 'size';

/// The object's content type.
const String fContentType = 'contentType';

/// The object's metadata.
const String fMetadata = 'metadata';
const String _fWrittenAt = 'writtenAt';

/// The time the object's age counts from.
const String fAgedFrom = 'agedFrom';
const String _fCrc32 = 'crc32';

/// Whether the record's parts are shared with another record.
const String fShared = 'shared';

/// The bytes a record keeps free for the fields of a later 2.x version: enough
/// for a mark on the age stamp, a commit number and a SHA-256 together. A store
/// that has taken a full record can never give it more room, so this number can
/// never be raised.
const int partRecordHeadroom = 256;

/// The pattern of the seal entry; its one group is the run table.
final RegExp _sealEntry = RegExp(
  encryptedObjectMetadata2_0.fields
      .firstWhere((field) => field.name == metaSeal)
      .pattern!,
);

final RegExp _crcText = RegExp(r'^[0-9a-f]{8}$');

/// A record of the store, read and checked.
final class StoredPartRecord {
  /// A record with the fields as they were stored.
  StoredPartRecord({
    required this.key,
    required this.storeRev,
    required this.known,
    required this.carried,
    required this.rev,
    required this.etag,
    required this.generation,
    required this.partCount,
    required this.partSize,
    required this.size,
    required this.contentType,
    required this.metadata,
    required this.writtenAt,
    required this.agedFrom,
    required this.crc32,
    required this.shared,
  });

  /// The key of the object.
  final String key;

  /// The store's own rev of the record, null when it checks no conditions.
  final String? storeRev;

  /// The record as it was read, with what this build does not know.
  final Map<String, Object?> known;

  /// The fields of the stored record this build does not know.
  final Carried carried;

  /// The rev of the object.
  final String rev;

  /// The etag the engine exposes, or null when its store has no conditions.
  final String? etag;

  /// The generation its parts are under.
  final String generation;

  /// How many parts the body has.
  final int partCount;

  /// The bytes of every part but the last.
  final int partSize;

  /// The bytes of the body.
  final int size;

  /// The content type, or null.
  final String? contentType;

  /// The metadata of the object.
  final Map<String, String> metadata;

  /// When the body was written.
  final DateTime writtenAt;

  /// The time the object's age counts from, when it is not the write.
  final DateTime? agedFrom;

  /// The CRC-32 of the body, when it was kept.
  final int? crc32;

  /// Whether the parts of [generation] are also named by a record of another
  /// key, after a move; a change of this record removes no part.
  final bool shared;
}

/// What stands at a key: a record this build can read, or one it cannot, with
/// what is still readable of it.
final class StandingPartRecord {
  /// A record that was read.
  StandingPartRecord.of(StoredPartRecord rec)
    : _rec = rec,
      _damage = null,
      key = rec.key,
      rev = rec.rev,
      storeRev = rec.storeRev,
      size = rec.size,
      writtenAt = rec.writtenAt,
      generation = rec.generation;

  /// A record that cannot be read, as [_damage] says.
  StandingPartRecord.unreadable(
    StorageError this._damage, {
    required this.key,
    required this.rev,
    required this.storeRev,
    required this.size,
    required this.writtenAt,
    required this.generation,
  }) : _rec = null;

  final StoredPartRecord? _rec;
  final StorageError? _damage;

  /// The key of the object.
  final String key;

  /// The rev of the object. A record that cannot be read has one made from its
  /// bytes, which no commit writes: it tells that record from another and from
  /// none.
  final String rev;

  /// The store's own rev of the record, null when it checks no conditions.
  final String? storeRev;

  /// The bytes of the body, 0 when the record does not tell.
  final int size;

  /// When the body was written, [unknownLastModified] when the record does not
  /// tell.
  final DateTime writtenAt;

  /// The generation its parts are under, null when the record does not tell.
  final String? generation;

  /// The record when it can be read, else null.
  StoredPartRecord? get readable => _rec;

  /// The record, or the error that says why it cannot be read.
  StoredPartRecord get whole => _rec ?? (throw _damage!);
}

/// The records of a part store: read, checked, built, listed.
final class PartRecords {
  /// Made once by the backend, after the parts it works with.
  PartRecords({
    required this._store,
    required this._conditional,
    required this.partSize,
    required this.checksum,
  });
  final SpecCheckedPartStore _store;
  final bool _conditional;

  /// The bytes of one part.
  final int partSize;

  /// Whether every object is stored with the CRC-32 of its body.
  final bool checksum;

  /// Where generations and revisions come from; a test replaces it to make
  /// two writers draw the same one.
  static Random random = Random.secure();

  /// The time a new generation is named for; a test replaces it to fix the
  /// time part of the tokens it expects.
  static DateTime Function() generationTime = systemTime;

  /// The time of the device, which [generationTime] is outside a test.
  static DateTime systemTime() => systemClock.now();

  static String _hex(int words) {
    final buffer = StringBuffer();
    for (var i = 0; i < words; i++) {
      buffer.write(
        random.nextInt(0x7fffffff).toRadixString(16).padLeft(8, '0'),
      );
    }
    return buffer.toString();
  }

  /// The rev of a new commit.
  static String newRev() => 'r${_hex(3)}';

  /// The record of [key], or null.
  Future<StoredPartRecord?> read(String key) async {
    final stored = await _stored(key);
    return stored == null ? null : parse(key, stored);
  }

  /// What stands at [key], or null: a change that needs nothing of the old
  /// record removes or replaces a damaged one. A record a newer build wrote is
  /// not damaged, and is refused as [read] refuses it.
  Future<StandingPartRecord?> standing(String key) async {
    final stored = await _stored(key);
    if (stored == null) return null;
    try {
      return StandingPartRecord.of(parse(key, stored));
    } on CorruptedObjectError catch (error) {
      return _unreadable(key, stored, error);
    }
  }

  /// [standing] for a listing, which keeps the entry of a record a newer build
  /// wrote as well.
  Future<StandingPartRecord?> listed(String key) async {
    final stored = await _stored(key);
    if (stored == null) return null;
    try {
      return StandingPartRecord.of(parse(key, stored));
    } on StorageError catch (error, stack) {
      if (!isUnreadableInfo(error)) Error.throwWithStackTrace(error, stack);
      return _unreadable(key, stored, error);
    }
  }

  Future<PartRecord?> _stored(String key) async {
    try {
      return await _store.readRecord(key);
    } on StorageError catch (error) {
      throw rekeyed(error, key);
    }
  }

  static StandingPartRecord _unreadable(
    String key,
    PartRecord stored,
    StorageError why,
  ) {
    Object? raw;
    try {
      raw = decodeStoredJson(stored.value);
    } on FormatException {
      raw = null;
    }
    final fields = raw is Map ? raw : const <Object?, Object?>{};
    final size = fields[_fSize];
    final writtenAt = fields[_fWrittenAt];
    final generation = fields[_fGeneration];
    return StandingPartRecord.unreadable(
      why,
      key: key,
      rev: 'unreadable ${Crc32.of(stored.value)}',
      storeRev: stored.etag,
      size: size is int && size > 0 ? size : 0,
      writtenAt:
          (writtenAt is int ? instantOfMillis(writtenAt) : null) ??
          unknownLastModified,
      generation: generation is String ? generation : null,
    );
  }

  /// [stored] checked; a record that breaks its shape is an error of [key].
  StoredPartRecord parse(String key, PartRecord stored) {
    if (_conditional && stored.etag == null) {
      throw StateError(
        'the PartStore says it checks conditions, and answered a record with '
        'no etag: PartStore.readRecord must give one with every record',
      );
    }
    final Map<String, Object?> raw;
    try {
      final decoded = decodeStoredJson(stored.value);
      if (decoded is! Map) throw const FormatException('not a map');
      raw = decoded.cast<String, Object?>();
    } on FormatException catch (error) {
      throw CorruptedObjectError(key, cause: 'unreadable record: $error');
    }
    refuseNewerPartStoreRecord(key, raw[_fVersion]);
    final decodedRecord = decodeRecord(partStoreObjectRecord1_0, raw);
    // No build writes a record that breaks its spec, and a rewrite of one would
    // end as a fault of cellar's own: the object is damaged.
    final problems = recordProblems(
      partStoreObjectRecord1_0,
      decodedRecord.known,
    );
    if (problems.isNotEmpty) {
      throw CorruptedObjectError(key, cause: problems.first);
    }
    final generation = raw[_fGeneration];
    final partCount = raw[_fPartCount];
    final recordPartSize = raw[_fPartSize];
    final size = raw[_fSize];
    final writtenMs = raw[_fWrittenAt];
    final writtenAt = writtenMs is int ? instantOfMillis(writtenMs) : null;
    final rev = raw[fRev];
    if (generation is! String ||
        partCount is! int ||
        recordPartSize is! int ||
        size is! int ||
        writtenAt == null ||
        rev is! String) {
      throw CorruptedObjectError(
        key,
        cause: 'the record misses a required field',
      );
    }
    if (recordPartSize < 1) {
      throw CorruptedObjectError(
        key,
        cause: 'the record has a part size below 1',
      );
    }
    if (size < 0 ||
        partCount != (size + recordPartSize - 1) ~/ recordPartSize) {
      throw CorruptedObjectError(
        key,
        cause: 'the record has $partCount parts for $size bytes',
      );
    }
    final contentTypeRaw = raw[fContentType];
    final contentType = contentTypeRaw is String ? contentTypeRaw : null;
    final metadataRaw = raw[fMetadata];
    final metadata = <String, String>{};
    if (metadataRaw is Map) {
      for (final MapEntry(key: name, :value) in metadataRaw.entries) {
        if (name is! String || value is! String) {
          throw CorruptedObjectError(
            key,
            cause: 'the record has metadata that is not text',
          );
        }
        metadata[name] = value;
      }
    }
    final agedRaw = raw[fAgedFrom];
    final agedFrom = agedRaw is int ? instantOfMicros(agedRaw) : null;
    final crcRaw = raw[_fCrc32];
    final crc32 = crcRaw is String && _crcText.hasMatch(crcRaw)
        ? int.parse(crcRaw, radix: 16)
        : null;
    return StoredPartRecord(
      key: key,
      storeRev: stored.etag,
      known: decodedRecord.known,
      carried: decodedRecord.carried,
      rev: rev,
      etag: _conditional ? rev : null,
      generation: generation,
      partCount: partCount,
      partSize: recordPartSize,
      size: size,
      contentType: contentType,
      metadata: metadata,
      writtenAt: writtenAt,
      agedFrom: agedFrom,
      crc32: crc32,
      shared: raw[fShared] == true,
    );
  }

  Uint8List _bytesOf(BuiltRecord record) =>
      Uint8List.fromList(utf8.encode(jsonEncode(record.map)));

  /// The bytes of [rec] with [overrides] applied: its known fields as stored,
  /// and its unknown fields kept.
  Uint8List rewritten(StoredPartRecord rec, Map<String, Object?> overrides) =>
      _bytesOf(
        buildRecord(partStoreObjectRecord1_0, {
          ...rec.known,
          ...overrides,
        }, carried: rec.carried),
      );

  /// Refuses a record of [length] bytes that the store cannot hold in one
  /// value.
  void checkRecordSize(String key, int length) {
    final limit = _store.maxValueBytes;
    if (length <= limit) return;
    throw WriteError(
      key,
      cause:
          'the record is $length bytes, above the store limit of $limit bytes',
    );
  }

  /// The bytes of a new record.
  Uint8List newRecord(
    String key, {
    required String generation,
    required int partCount,
    required int recordPartSize,
    required int size,
    required String? contentType,
    required Map<String, String> metadata,
    required DateTime writtenAt,
    DateTime? agedFrom,
    int? crc32,
  }) {
    final bytes = _bytesOf(
      buildRecord(partStoreObjectRecord1_0, {
        _fVersion: partStoreFormatVersion,
        fRev: newRev(),
        _fGeneration: generation,
        _fPartCount: partCount,
        _fPartSize: recordPartSize,
        _fSize: size,
        fContentType: contentType,
        fMetadata: metadata,
        _fWrittenAt: writtenAt.toUtc().millisecondsSinceEpoch,
        if (agedFrom != null)
          fAgedFrom: agedFrom.toUtc().microsecondsSinceEpoch,
        if (crc32 != null) _fCrc32: Crc32.text(crc32),
      }),
    );
    checkRecordSize(key, bytes.length);
    return bytes;
  }

  /// Refuses a change whose record could not hold every field cellar adds to it
  /// later, before any part is put. It is sized with the largest numbers, an
  /// age stamp, the mark of a shared generation and a checksum, whatever this
  /// instance writes itself, and [partRecordHeadroom] for a later version. So
  /// an object the store takes can always be stamped, copied and moved.
  ///
  /// The encryption layer's seal entry is counted at its longest, since a later
  /// move or change of the wrapping key can write a longer one: 244 characters,
  /// or, with a run table, the table as it is and the wrapped data key at 166
  /// characters. Text that does not match the entry's pattern counts as the
  /// longer of its real length and 244, and the store refuses nothing on shape,
  /// since judging an entry is the layer's job.
  void checkProjectedRecord(
    String key,
    String? contentType,
    Map<String, String> metadata,
  ) {
    final bytes = _bytesOf(
      buildRecord(partStoreObjectRecord1_0, {
        _fVersion: partStoreFormatVersion,
        fRev: 'r${'0' * 24}',
        _fGeneration: '0' * 32,
        _fPartCount: 999999999999999,
        _fPartSize: 999999999999999,
        _fSize: 999999999999999,
        fContentType: contentType,
        fMetadata: _withLongestSeal(metadata),
        _fWrittenAt: 999999999999999,
        // Sixteen digits, and the largest whole number a browser keeps.
        fAgedFrom: 9007199254740991,
        fShared: true,
        _fCrc32: '00000000',
      }),
    );
    final needed = bytes.length + partRecordHeadroom;
    if (needed <= _store.maxValueBytes) return;
    throw WriteError(
      key,
      cause:
          'the record for this metadata needs room for $needed bytes, '
          'above the store limit of ${_store.maxValueBytes} bytes',
    );
  }

  /// [metadata] with the seal entry, when it has one, filled up to its longest.
  static Map<String, String> _withLongestSeal(Map<String, String> metadata) {
    final entry = metadata[metaSeal];
    if (entry == null) return metadata;
    final runs = _sealEntry.firstMatch(entry)?.group(1) ?? '';
    final rest = entry.substring(0, entry.length - runs.length);
    return {
      ...metadata,
      metaSeal: '${rest.padRight(metaSealLongestValue, '0')}$runs',
    };
  }

  /// What a caller sees of [rec].
  ObjectInfo info(String key, StoredPartRecord rec) => ObjectInfo(
    key: key,
    size: rec.size,
    storedBytes: rec.size,
    contentType: rec.contentType,
    metadata: rec.metadata,
    lastModified: rec.writtenAt,
    encrypted: false,
    etag: rec.etag,
    agedFrom: rec.agedFrom,
  );

  /// Refuses what the store cannot do for a write: a condition it cannot
  /// check, and encryption, which no part store has.
  void checkWriteConditions(String key, WriteOptions options) {
    refuseEncryptionAsked(key, options, 'PartStoreBackend');
    if (_conditional) {
      checkConditionsExclusive(options);
    } else {
      refuseWriteConditions(key, options, runtimeType.toString());
    }
  }

  /// Throws when what is there now does not meet the caller's condition. An
  /// etag cannot be compared with a record that cannot be read: its error is
  /// thrown.
  void checkCaller(
    String key,
    StandingPartRecord? standing, {
    required bool ifAbsent,
    required String? ifMatch,
  }) {
    if (!ifAbsent && ifMatch == null) return;
    final actual = ifAbsent ? standing?.readable?.etag : standing?.whole.etag;
    if (ifAbsent ? standing == null : actual == ifMatch) return;
    throw PreconditionFailedError(key, expected: ifMatch, actual: actual);
  }

  /// Throws when an object above or below [key] exists.
  Future<void> requireFreeKey(String key) async {
    if (await _stored(key) != null) return;
    for (final ancestor in keyAncestors(key)) {
      if (await _stored(ancestor) != null) {
        throw KeyConflictError(key, conflictsWith: ancestor);
      }
    }
    final below = await listAllKeys('$key/');
    if (below.isNotEmpty) {
      throw KeyConflictError(key, conflictsWith: below.first);
    }
  }

  /// Every key under [prefix], without cellar's own records.
  Future<List<String>> listAllKeys(String prefix) async {
    final keys = <String>[];
    String? cursor;
    do {
      final PartKeyPage page;
      try {
        page = await _store.listRecords(prefix, cursor: cursor, limit: 256);
      } on StorageError catch (error) {
        throw rekeyed(error, prefix);
      }
      for (final key in page.keys) {
        if (!isReservedRecordName(key)) keys.add(key);
      }
      cursor = page.cursor;
    } while (cursor != null);
    return keys;
  }
}
