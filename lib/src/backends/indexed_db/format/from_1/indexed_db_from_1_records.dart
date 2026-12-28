/// The records 1.0.0 wrote into `files`: their shapes, parsed and checked.
library;

import 'dart:js_interop';
import 'dart:math';
import 'dart:typed_data';

import 'package:cellar/src/backends/indexed_db/format/old_objects.dart';
import 'package:cellar/src/contract/errors.dart' show CorruptedObjectError;
import 'package:cellar/src/foundation/chunk_buffer/chunk_buffer.dart';
import 'package:cellar/src/foundation/instants.dart';
import 'package:cellar/src/rules/reserved_metadata.dart' show metaRemoved;

import 'indexed_db_from_1_names.dart';

const Set<String> _layerNames = {
  indexedDbFrom1GenerationField,
  indexedDbFrom1ChunkCountField,
  indexedDbFrom1TotalSizeField,
};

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
    this.removed = false,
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

  /// Whether the record is a removal record: no object stands at [key], and
  /// the chunks of [generation] below [chunkCount] are still its chunks.
  final bool removed;

  /// The body, for a plain record.
  final Uint8List? body;

  /// The etag of an object that has no rev.
  String get etag => 't${writtenAt.millisecondsSinceEpoch}';

  /// The object as the engine of the older objects sees it.
  ///
  /// The key and the generation name one object for certain. Nothing in 2.0.0
  /// writes an object into `files`: this reader reads, deletes, and turns a
  /// manifest into a removal record. A 1.0.0 tab cannot open the database at
  /// version 2000. So an old object can only stay or go.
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
  external factory _V1Record({
    required JSAny? body,
    required JSAny? contentType,
    required JSObject? metadata,
    required JSAny? writtenAt,
  });
  external JSAny? get body;
  external JSAny? get contentType;
  external JSObject? get metadata;
  external JSAny? get writtenAt;
}

/// The bytes of the record [record].
Uint8List bodyOf(String key, JSAny record) {
  final body = (record as _V1Record).body;
  // A copy: a view would keep the browser's own buffer, and a stream of
  // parts must hold one part of the browser's values at a time.
  final Uint8List bytes;
  if (body.isA<JSUint8Array>()) {
    bytes = (body! as JSUint8Array).toDart;
  } else if (body.isA<JSArrayBuffer>()) {
    bytes = (body! as JSArrayBuffer).toDart.asUint8List();
  } else {
    throw CorruptedObjectError(key, cause: 'Unexpected record body format');
  }
  final copy = newChunkBuffer(bytes.length);
  fillChunkBuffer(copy, 0, bytes, 0, bytes.length);
  return copy;
}

/// The value [metaRemoved] holds in a removal record.
const String _removalValue = '1';

/// The removal record of [manifest], written over the manifest's own row when
/// its object is replaced or deleted. It keeps the generation and the chunk
/// count, so the chunks stay chunks until they are reaped. The manifest must
/// name at least one chunk: 1.0.0 gave an object of no bytes no chunk, so a
/// row of size 0 that names chunks is never an object of an application,
/// whatever names its own metadata has.
JSObject removalRecordOf(From1Record manifest) => _V1Record(
  body: Uint8List(0).toJS,
  contentType: null,
  metadata:
      <String, String>{
            indexedDbFrom1GenerationField: '${manifest.generation}',
            indexedDbFrom1ChunkCountField: '${manifest.chunkCount}',
            indexedDbFrom1TotalSizeField: '0',
            metaRemoved: _removalValue,
          }.jsify()!
          as JSObject,
  writtenAt: manifest.writtenAt.millisecondsSinceEpoch.toJS,
);

/// What the manifest record [raw] says: the object of [key], or that it was
/// removed (see [removalRecordOf]).
From1Record parseOld(String key, JSAny raw) {
  final rec = raw as _V1Record;
  final writtenAt = _writtenAtOf(key, rec);
  final metadata = _textOf(key, rec);
  final generation =
      int.tryParse(metadata[indexedDbFrom1GenerationField] ?? '') ?? 0;
  final chunkCount =
      int.tryParse(metadata[indexedDbFrom1ChunkCountField] ?? '') ?? 0;
  final size = int.tryParse(metadata[indexedDbFrom1TotalSizeField] ?? '') ?? 0;
  String? contentType;
  final ct = rec.contentType;
  if (ct.isA<JSString>()) contentType = (ct! as JSString).toDart;
  final removed =
      size == 0 &&
      chunkCount > 0 &&
      contentType == null &&
      metadata.length == _layerNames.length + 1 &&
      metadata[metaRemoved] == _removalValue;
  final userMetadata = {
    if (!removed)
      for (final entry in metadata.entries)
        if (!_layerNames.contains(entry.key)) entry.key: entry.value,
  };
  final writtenMs = writtenAt.millisecondsSinceEpoch;
  final metaKey = [
    for (final entry in userMetadata.entries)
      '${entry.key}\u0001${entry.value}',
  ]..sort();
  final signature =
      '$writtenMs|$generation|$chunkCount|$size|'
      '${contentType ?? '\u0000'}|${metaKey.join('\u0002')}';
  return From1Record(
    key: key,
    generation: generation,
    chunkCount: chunkCount,
    size: size,
    contentType: contentType,
    metadata: userMetadata,
    writtenAt: writtenAt,
    signature: signature,
    removed: removed,
  );
}

/// The object of [key] whose record [raw] cannot be read, for [damage], with
/// the size and the time the record still tells.
OldObject damagedObject(String key, JSAny raw, CorruptedObjectError damage) {
  final rec = raw as _V1Record;
  final size = _metadataOf(rec)[indexedDbFrom1TotalSizeField];
  final writtenMs = wholeNumberOf(rec.writtenAt?.dartify());
  return OldObject.damaged(
    key: key,
    size: size is String ? max(int.tryParse(size) ?? 0, 0) : 0,
    writtenAt: instantOfMillis(writtenMs ?? 0) ?? DateTime.utc(1970),
    damage: damage,
  );
}

/// When the body of [rec] was written. A time that is no whole number of
/// milliseconds, or that no [DateTime] holds, is damage: 1.0.0 wrote none.
DateTime _writtenAtOf(String key, _V1Record rec) {
  final milliseconds = wholeNumberOf(rec.writtenAt?.dartify());
  final instant = milliseconds == null ? null : instantOfMillis(milliseconds);
  if (instant != null) return instant;
  throw CorruptedObjectError(
    key,
    cause: 'IndexedDB record missing writtenAt — clear and rewrite.',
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
  final metadata = {
    for (final entry in rawMeta.entries)
      if (!_layerNames.contains(entry.key)) entry.key: entry.value,
  };
  String? contentType;
  final ct = rec.contentType;
  if (ct.isA<JSString>()) contentType = (ct! as JSString).toDart;
  final writtenAt = _writtenAtOf(key, rec);
  final writtenMs = writtenAt.millisecondsSinceEpoch;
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
    writtenAt: writtenAt,
    signature:
        'p|$writtenMs|${bytes.length}|'
        '${contentType ?? '\u0000'}|${metaKey.join('\u0002')}',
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
