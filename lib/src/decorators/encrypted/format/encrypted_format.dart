/// The encryption layer's format number, state mark codec and refusal.
///
/// `born` may be lower than the truth, never higher. A reader takes 1 to mean
/// "objects of the older layout may be here", never that they are: the mark says
/// 2 only after a complete walk found nothing but cellar's own state records.
///
/// The state mark lives at `encryptedStateKey` in the inner backend: `v` is the
/// layout version, `minor` is the highest minor a build wrote into it, `born`
/// is the format the store was created at (absent means 1; written once and
/// never rewritten). Unknown fields are kept on a rewrite.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:cellar/src/contract/errors.dart'
    show
        CorruptedRecordError,
        IncompatibleStoreError,
        PreconditionFailedError,
        StorageError,
        WriteError;
import 'package:cellar/src/contract/storage_backend.dart';
import 'package:cellar/src/contract/write_options.dart';
import 'package:cellar/src/format/mark_law.dart'
    show buildMinorOf, encryptionOwner, readerField, writerField;
import 'package:cellar/src/format/record_check.dart';
import 'package:cellar/src/format/specs/encryption/format_2_0.dart'
    show encryptionStateMark2_0;
import 'package:cellar/src/foundation/stored_json.dart';
import 'package:cellar/src/rules/key_validation.dart' show encryptedStateKey;

/// The version of the encryption layer's leftovers this code handles.
const int encryptedStoreVersion = 2;

const String _versionField = 'v';
const String _bornField = 'born';
const String _minorField = 'minor';

/// One encryption state mark as read from the inner backend.
final class EncryptedFormatMark {
  /// Builds a read mark; [present] is false when no readable mark exists.
  const EncryptedFormatMark({
    required this.version,
    required this.born,
    required this.minor,
    required this.writer,
    required this.reader,
    required this.carried,
    required this.present,
    this.etag,
  });

  /// The etag of the mark as it was read; null when no mark was read.
  final String? etag;

  /// The layout version the mark states; 1 when absent.
  final int version;

  /// The format the store was born at; 1 when the mark lacks it.
  final int born;

  /// The highest minor a build wrote into the mark; 0 when the mark lacks it.
  final int minor;

  /// The lowest minor that may change the store, null when the mark lacks it.
  final int? writer;

  /// The lowest minor that may use the store, null when the mark lacks it.
  final int? reader;

  /// Fields of the mark this build does not know, kept on a rewrite.
  final Carried carried;

  /// Whether a readable mark was found.
  final bool present;
}

const EncryptedFormatMark _absent = EncryptedFormatMark(
  version: 1,
  born: 1,
  minor: 0,
  writer: null,
  reader: null,
  carried: Carried.none,
  present: false,
);

/// Reads the encryption state mark from [inner]. An absent mark is version 1
/// and born 1. A present mark that is not a JSON map with a whole version of 1
/// or more, or whose minor is present and not a whole number of 0 or more,
/// throws [CorruptedRecordError]: no build wrote such a mark. A mark newer
/// than this build refuses.
Future<EncryptedFormatMark> readEncryptedFormatMark(
  StorageBackend inner,
) async {
  final info = await inner.head(encryptedStateKey);
  if (info == null) return _absent;
  final bytes = await inner.read(encryptedStateKey);
  final Object? json;
  try {
    json = decodeStoredJson(bytes);
  } on FormatException catch (error) {
    throw CorruptedRecordError(encryptedStateKey, cause: error);
  }
  if (json is! Map) {
    throw CorruptedRecordError(
      encryptedStateKey,
      cause: 'the mark is not a JSON map',
    );
  }
  final raw = json.cast<String, Object?>();
  final version = raw[_versionField];
  if (version is! int || version < 1) {
    throw CorruptedRecordError(
      encryptedStateKey,
      cause: 'the mark has no whole version of 1 or more',
    );
  }
  final minor = raw[_minorField];
  if (minor != null && (minor is! int || minor < 0)) {
    throw CorruptedRecordError(
      encryptedStateKey,
      cause: 'the mark has a minor that is not a whole number of 0 or more',
    );
  }
  final writer = raw[writerField];
  final reader = raw[readerField];
  for (final gate in [writer, reader]) {
    if (gate != null && (gate is! int || gate < 0)) {
      throw CorruptedRecordError(
        encryptedStateKey,
        cause: 'the mark has a gate that is not a whole number of 0 or more',
      );
    }
  }
  if (version > encryptedStoreVersion) {
    throw IncompatibleStoreError(
      key: encryptedStateKey,
      found: version,
      opensOldest: 1,
      opensNewest: encryptedStoreVersion,
    );
  }
  final born = raw[_bornField];
  return EncryptedFormatMark(
    version: version,
    born: born is int && born >= 1 ? born : 1,
    minor: minor is int ? minor : 0,
    writer: writer as int?,
    reader: reader as int?,
    carried: decodeRecord(encryptionStateMark2_0, raw).carried,
    present: true,
    etag: info.etag,
  );
}

/// Writes the current state mark. A present mark keeps its `born` and
/// unknown fields, and its minor when that is higher than this build's; a new
/// mark takes [born] when given, else the current format for a [fresh] store
/// and 1 for an older store.
///
/// The write is conditional when the inner backend has conditions: a mark that
/// was read is replaced only while it is the one read (`ifMatch` its etag), and
/// a mark that was not read is created only where none stands (`ifAbsent`).
/// [afterClear] says the store was cleared since the read, so the mark is
/// absent and the write is a create. A write that loses the condition is
/// dropped like a full disk: the other writer's mark stands.
Future<void> writeEncryptedFormatMark(
  StorageBackend inner, {
  EncryptedFormatMark? existing,
  required bool fresh,
  int? born,
  bool afterClear = false,
  bool mustLand = false,
}) async {
  final kept = existing != null && existing.present ? existing : null;
  final conditional = inner.capabilities.conditions;
  final replacesRead = !afterClear && kept?.etag != null;
  final chosenBorn = kept?.born ?? born ?? (fresh ? encryptedStoreVersion : 1);
  final buildMinor = buildMinorOf(encryptionOwner);
  final storeMinor = kept?.minor ?? 0;
  final map = buildRecord(encryptionStateMark2_0, {
    _versionField: encryptedStoreVersion,
    _bornField: chosenBorn,
    _minorField: storeMinor > buildMinor ? storeMinor : buildMinor,
  }, carried: kept?.carried ?? Carried.none).map;
  try {
    await inner.write(
      encryptedStateKey,
      Uint8List.fromList(utf8.encode(jsonEncode(map))),
      WriteOptions(
        encrypt: false,
        ifAbsent: conditional && !replacesRead,
        ifMatch: conditional && replacesRead ? kept!.etag : null,
      ),
    );
  } on StorageError catch (error, stack) {
    // A mark the layer owes is written before its next change, and that change
    // waits for it, so a write that fails throws. Otherwise the rung is
    // idempotent and runs again at the next open, and this open is still usable.
    if (!mustLand) return;
    if (error is WriteError || error is PreconditionFailedError) {
      Error.throwWithStackTrace(error, stack);
    }
    throw WriteError(encryptedStateKey, cause: error);
  }
}

/// Writes the mark that the owing instance's [owed] facts and the [found] mark
/// merge into, when the two differ: `born` the lower, `minor` the highest of the
/// two and this build's, `writer` and `reader` the higher of each pair, and the
/// unknown fields of both, [found]'s winning where both have a name. Answers
/// whether it wrote. The write is conditional on [found]'s etag, so a
/// [PreconditionFailedError] says the mark changed since it was read.
Future<bool> writeMergedFormatMark(
  StorageBackend inner, {
  required EncryptedFormatMark found,
  EncryptedFormatMark? owed,
  required int buildMinor,
}) async {
  final writer = _higher(found.writer, owed?.writer);
  final reader = _higher(found.reader, owed?.reader);
  final born = owed == null || found.born <= owed.born ? found.born : owed.born;
  var minor = found.minor > buildMinor ? found.minor : buildMinor;
  if (owed != null && owed.minor > minor) minor = owed.minor;
  final merged = <String, Object?>{
    ...?owed?.carried.fields,
    ...found.carried.fields,
    _versionField: encryptedStoreVersion,
    _bornField: born,
    _minorField: minor,
    if (writer != null) writerField: writer,
    if (reader != null) readerField: reader,
  };
  final current = <String, Object?>{
    ...found.carried.fields,
    _versionField: found.version,
    _bornField: found.born,
    _minorField: found.minor,
    if (found.writer != null) writerField: found.writer,
    if (found.reader != null) readerField: found.reader,
  };
  if (_canonical(merged) == _canonical(current)) return false;
  await inner.write(
    encryptedStateKey,
    Uint8List.fromList(utf8.encode(jsonEncode(merged))),
    WriteOptions(
      encrypt: false,
      ifMatch: inner.capabilities.conditions ? found.etag : null,
    ),
  );
  return true;
}

int? _higher(int? a, int? b) => a == null ? b : (b == null || a >= b ? a : b);

/// [fields] as JSON with its names in order, so two maps of the same fields
/// compare equal whatever order they were built in.
String _canonical(Map<String, Object?> fields) => jsonEncode({
  for (final name in fields.keys.toList()..sort()) name: fields[name],
});
