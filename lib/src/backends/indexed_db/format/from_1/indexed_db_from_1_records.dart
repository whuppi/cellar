/// The records 1.0.0 wrote into `files`: their shapes, parsed and checked.
library;

import 'dart:js_interop';
import 'dart:typed_data';

import 'package:cellar/src/backends/indexed_db/format/old_objects.dart';
import 'package:cellar/src/contract/errors.dart' show CorruptedObjectError;

import 'indexed_db_from_1_names.dart';

const Set<String> _layerNames = {
  indexedDbFrom1GenerationField,
  indexedDbFrom1ChunkCountField,
  indexedDbFrom1TotalSizeField,
  indexedDbFrom1CrcField,
};

/// How 1.0.0 wrote a CRC-32: eight lower-case hex characters.
final RegExp from1CrcText = RegExp(indexedDbFrom1CrcPattern);

/// One object 1.0.0 stored, with what its records say of it.
final class From1Record {
  /// An object read from its records.
  From1Record({
    required this.key,
    required this.generation,
    required this.chunkCount,
    required this.size,
    required this.contentType,
    required this.metadata,
    required this.writtenAt,
    required this.signature,
    this.crc32,
    this.body,
  });

  /// The key of the object.
  final String key;

  /// The generation its chunks are under; 0 for a plain record.
  final int generation;

  /// How many chunks it has; 0 for a plain record.
  final int chunkCount;

  /// The bytes of the body.
  final int size;

  /// The content type, or null.
  final String? contentType;

  /// The metadata the application wrote.
  final Map<String, String> metadata;

  /// When it was written.
  final DateTime writtenAt;

  /// What tells this version of the object from another.
  final String signature;

  /// The checksum kept with it, or null.
  final String? crc32;

  /// The body, for a plain record.
  final Uint8List? body;

  /// The etag of an object that has no rev.
  String get etag => 't${writtenAt.millisecondsSinceEpoch}';

  /// The object as the engine of the older objects sees it.
  OldObject object() => OldObject(
    key: key,
    size: size,
    contentType: contentType,
    metadata: metadata,
    writtenAt: writtenAt,
    etag: etag,
    proof: signature,
    lease: '$indexedDbFrom1LeasePrefix$generation:$key',
  );
}

@JS()
extension type _V1Record._(JSObject _) implements JSObject {
  external JSAny? get body;
  external JSAny? get contentType;
  external JSObject? get metadata;
  external JSAny? get writtenAt;
}

/// The bytes of the record [record].
Uint8List bodyOf(String key, JSAny record) {
  final body = (record as _V1Record).body;
  if (body.isA<JSUint8Array>()) return (body! as JSUint8Array).toDart;
  if (body.isA<JSArrayBuffer>()) {
    return (body! as JSArrayBuffer).toDart.asUint8List();
  }
  throw CorruptedObjectError(key, cause: 'Unexpected record body format');
}

/// The object of the manifest record [raw].
From1Record parseOld(String key, JSAny raw) {
  final rec = raw as _V1Record;
  final written = rec.writtenAt;
  if (!written.isA<JSNumber>()) {
    throw CorruptedObjectError(
      key,
      cause: 'IndexedDB record missing writtenAt — clear and rewrite.',
    );
  }
  final metadata = _textOf(key, rec);
  final generation =
      int.tryParse(metadata[indexedDbFrom1GenerationField] ?? '') ?? 0;
  final chunkCount =
      int.tryParse(metadata[indexedDbFrom1ChunkCountField] ?? '') ?? 0;
  final size = int.tryParse(metadata[indexedDbFrom1TotalSizeField] ?? '') ?? 0;
  final crcRaw = metadata[indexedDbFrom1CrcField];
  final crc32 = crcRaw != null && from1CrcText.hasMatch(crcRaw) ? crcRaw : null;
  final userMetadata = {
    for (final entry in metadata.entries)
      if (!_layerNames.contains(entry.key)) entry.key: entry.value,
  };
  String? contentType;
  final ct = rec.contentType;
  if (ct.isA<JSString>()) contentType = (ct! as JSString).toDart;
  final writtenMs =
      wholeNumberOf(written.dartify()) ?? (written! as JSNumber).toDartInt;
  final metaKey = [
    for (final entry in userMetadata.entries)
      '${entry.key}\u0001${entry.value}',
  ]..sort();
  final signature =
      '$writtenMs|$generation|$chunkCount|$size|${crc32 ?? ''}|'
      '${contentType ?? '\u0000'}|${metaKey.join('\u0002')}';
  return From1Record(
    key: key,
    generation: generation,
    chunkCount: chunkCount,
    size: size,
    contentType: contentType,
    metadata: userMetadata,
    writtenAt: DateTime.fromMillisecondsSinceEpoch(writtenMs, isUtc: true),
    signature: signature,
    crc32: crc32,
  );
}

/// The key of the manifest of [key].
String manifestKey(String key) => '$key$indexedDbFrom1ManifestSuffix';

/// The key of one chunk of [key].
String chunkKeyOf(String key, int generation, int index) =>
    '${key}__g${generation}__c$index';

Map<Object?, Object?> _metadataOf(_V1Record rec) {
  final map = rec.metadata?.dartify();
  return map is Map ? map : const {};
}

/// The metadata of [rec], every name and value of which is text.
Map<String, String> _textOf(String key, _V1Record rec) {
  final text = <String, String>{};
  for (final MapEntry(key: name, :value) in _metadataOf(rec).entries) {
    if (name is! String || value is! String) {
      throw CorruptedObjectError(key, cause: 'Unexpected metadata format');
    }
    text[name] = value;
  }
  return text;
}

/// Whether [raw] is a manifest.
bool isManifestShape(JSAny raw) =>
    raw.isA<JSObject>() &&
    _metadataOf(raw as _V1Record).containsKey(indexedDbFrom1ChunkCountField);

/// Whether [raw] is a plain object's record.
bool isPlainShape(JSAny raw) {
  if (!raw.isA<JSObject>()) return false;
  final rec = raw as _V1Record;
  if (!rec.writtenAt.isA<JSNumber>()) return false;
  return !_metadataOf(rec).containsKey(indexedDbFrom1ChunkCountField);
}

/// The object of the plain record [raw].
From1Record parsePlain(String key, JSAny raw) {
  final rec = raw as _V1Record;
  final bytes = bodyOf(key, raw);
  final rawMeta = _textOf(key, rec);
  final crcRaw = rawMeta[indexedDbFrom1CrcField];
  final crc32 = crcRaw != null && from1CrcText.hasMatch(crcRaw) ? crcRaw : null;
  final metadata = {
    for (final entry in rawMeta.entries)
      if (!_layerNames.contains(entry.key)) entry.key: entry.value,
  };
  String? contentType;
  final ct = rec.contentType;
  if (ct.isA<JSString>()) contentType = (ct! as JSString).toDart;
  final writtenMs =
      wholeNumberOf(rec.writtenAt.dartify()) ??
      (rec.writtenAt! as JSNumber).toDartInt;
  final metaKey = [
    for (final entry in metadata.entries) '${entry.key}\u0001${entry.value}',
  ]..sort();
  return From1Record(
    key: key,
    generation: 0,
    chunkCount: 0,
    size: bytes.length,
    contentType: contentType,
    metadata: metadata,
    writtenAt: DateTime.fromMillisecondsSinceEpoch(writtenMs, isUtc: true),
    signature:
        'p|$writtenMs|${bytes.length}|${crc32 ?? ''}|'
        '${contentType ?? '\u0000'}|${metaKey.join('\u0002')}',
    crc32: crc32,
    body: bytes,
  );
}

/// [value] as a whole number, or null when it is none.
int? wholeNumberOf(Object? value) {
  if (value is double) {
    if (!value.isFinite) return null;
    if (value != value.truncateToDouble()) return null;
    if (value.abs() > 9007199254740992.0) return null;
    return value.toInt();
  }
  if (value is int) return value;
  return null;
}

/// The CRC-32 of 1.0.0, a frozen copy: a reader of a format imports no code
/// that may change.
final class From1Crc32 {
  static final Uint32List _table = _buildTable();

  static Uint32List _buildTable() {
    final table = Uint32List(256);
    for (var n = 0; n < 256; n++) {
      var c = n;
      for (var k = 0; k < 8; k++) {
        c = c & 1 == 1 ? 0xEDB88320 ^ (c >> 1) : c >> 1;
      }
      table[n] = c;
    }
    return table;
  }

  /// [value] as 1.0.0 wrote it.
  static String text(int value) => value.toRadixString(16).padLeft(8, '0');

  /// The CRC-32 of [bytes].
  static int of(List<int> bytes) => (From1Crc32()..add(bytes)).value;

  int _state = 0xFFFFFFFF;

  /// Adds [bytes].
  void add(List<int> bytes) {
    var c = _state;
    for (final byte in bytes) {
      c = _table[(c ^ byte) & 0xFF] ^ (c >> 8);
    }
    _state = c;
  }

  /// The CRC-32 of the bytes added so far.
  int get value => (_state ^ 0xFFFFFFFF) & 0xFFFFFFFF;
}
