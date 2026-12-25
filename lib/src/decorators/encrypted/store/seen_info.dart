import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/contract/list_page.dart';
import 'package:cellar/src/contract/object_info.dart';
import 'package:cellar/src/contract/storage_backend.dart';
import 'package:cellar/src/decorators/encrypted/encrypted_geometry.dart';
import 'package:cellar/src/decorators/encrypted/object_encryptor.dart';
import 'package:cellar/src/decorators/encrypted/store/encrypted_names.dart';
import 'package:cellar/src/format/record_check.dart' show buildRecord;
import 'package:cellar/src/format/specs/encryption/format_2_0.dart'
    show encryptedObjectMetadata2_0;
import 'package:cellar/src/rules/metadata_validation.dart';
import 'package:cellar/src/rules/reserved_metadata.dart';

/// The cause of the error of a ciphertext with no whole final chunk.
const String cutToHeader = 'ciphertext shorter than its own framing';

/// What a caller sees of a stored object: its own metadata and the plaintext
/// size.
final class SeenInfo {
  /// Made once by the backend, after the parts it works with.
  SeenInfo({
    required this._inner,
    required this._encryptor,
    required this._storeBorn,
  });
  final StorageBackend _inner;
  final ObjectEncryptor _encryptor;

  /// The store's birth, read once the opening step has run.
  final int Function() _storeBorn;

  /// How often [head] starts over when the object changes under it.
  static const int _headAttempts = 4;

  /// The inner backend's record of [key], or null when there is no object: what
  /// every step of the layer judges the object by.
  ///
  /// A record the store holds and cannot read says nothing, so the bytes decide,
  /// as they did for the build whose power cut can leave such a record: an
  /// object that begins with a header the encryptor accepts is given the name
  /// that says it is encrypted. A plain object that happens to begin with one is
  /// then taken for encrypted, and its read fails. The etag and the bytes are of
  /// one version.
  Future<ObjectInfo?> head(String key) async {
    for (var attempt = 0; attempt < _headAttempts; attempt++) {
      final info = await _inner.head(key);
      if (info is! DamagedObjectInfo) return info;
      final Uint8List first;
      try {
        first = await _inner.readRange(
          key,
          start: 0,
          length: _encryptor.headerSize,
        );
      } on ObjectNotFoundError {
        continue;
      }
      if ((await _inner.head(key))?.etag != info.etag) continue;
      return _encryptor.isEncrypted(first)
          ? info.copyWith(metadata: const {metaEncrypted: 'true'})
          : info;
    }
    throw ReadError(key, cause: 'the object kept being replaced');
  }

  /// Whether [info] is an encrypted object, by its record.
  bool isEncrypted(ObjectInfo info) =>
      isEncryptedRecord(info.metadata, _storeBorn());

  /// Whether the plaintext size of [info] comes from a header read: an
  /// encrypted object whose metadata names no size.
  bool needsHeader(ObjectInfo info) =>
      isEncrypted(info) && _namedSize(info, strict: true) == null;

  /// Whether the metadata of the encrypted object [info] names a plaintext of
  /// no bytes. Only such an object may end at its header: with no size named, a
  /// header alone is a ciphertext that was cut.
  bool namesEmpty(ObjectInfo info) => _namedSize(info, strict: false) == 0;

  /// The information of the version [listed] describes, its plaintext size read
  /// from the header. Both inner heads must name that version around the read,
  /// so the size is of that version; null when the key holds another one.
  Future<ObjectInfo?> seenInfoOf(ObjectInfo listed) async {
    final before = await head(listed.key);
    if (before == null || before.etag != listed.etag) return null;
    final geometry = await this.geometry(listed.key, before);
    final after = await _inner.head(listed.key);
    if (after == null || after.etag != listed.etag) return null;
    return _asSeen(before, size: geometry.originalSize);
  }

  /// [info] of an object as a caller sees it. For encrypted files, the
  /// PLAINTEXT size: `ObjectInfo.size` is a logical-size guarantee. The
  /// metadata first (no byte reads): the size a buffered write stored, else
  /// the size that follows from the chunk size a streamed write stored;
  /// otherwise resolve from the header / ciphertext framing. A header that
  /// can't even parse means the object can't be decrypted at all — surface
  /// that as corruption instead of quietly reporting ciphertext size.
  Future<ObjectInfo> of(ObjectInfo info) async {
    if (!isEncrypted(info)) {
      return info.copyWith(metadata: _callerOf(info.metadata));
    }
    final named = _namedSize(info, strict: true);
    if (named != null) return _asSeen(info, size: named);
    final g = await geometry(info.key, info);
    return _asSeen(info, size: g.originalSize);
  }

  /// The plaintext size the metadata of the encrypted object [info] names,
  /// with no byte read: [metaOriginalSize] when present, else the size that
  /// follows from [metaEncryptionChunkSize] and the stored length. Null when
  /// it names neither. A chunk size over a stored length shorter than its own
  /// framing throws [CorruptedObjectError] when [strict], and names nothing
  /// otherwise.
  int? _namedSize(ObjectInfo info, {required bool strict}) {
    final storeBorn = _storeBorn();
    final size = namedOriginalSize(info.metadata, storeBorn);
    final chunk = info.metadata[metaEncryptionChunkSize];
    final named = namedEncryptedGeometrySize(
      metadata: {
        if (size != null) metaOriginalSize: size,
        if (chunk != null) metaEncryptionChunkSize: chunk,
      },
      storedSize: info.size,
      headerSize: _encryptor.headerSize,
      macSize: _encryptor.chunkMacSize,
    );
    if (named.originalSize != null) return named.originalSize;
    if (!named.invalidFraming || !strict) return null;
    throw CorruptedObjectError(info.key, cause: cutToHeader);
  }

  /// [info] as a caller sees it: an encrypted object's metadata holds only
  /// what the caller wrote, since [encryptedMetadataNames] are this layer's
  /// own and a later build's names are left out, and [ObjectInfo.encrypted]
  /// says what they said. [size] replaces the stored (ciphertext) size.
  ObjectInfo _asSeen(ObjectInfo info, {required int size}) => info.copyWith(
    size: size,
    metadata: _callerOf(info.metadata),
    encrypted: true,
  );

  /// The caller's view of a record's metadata: the names of a later build
  /// go, the names this build knows stay for the layer above (see
  /// [isLaterCellarName]), and the layer's own names are left out.
  Map<String, String> _callerOf(Map<String, String> metadata) =>
      callerMetadata(metadata, _storeBorn(), allCellarNames: false);

  /// [metadata] without the names this layer keeps and the names cellar keeps
  /// (see [isCellarName]): what a new copy of its bytes starts with.
  Map<String, String> withoutOwnNames(Map<String, String> metadata) =>
      callerMetadata(metadata, _storeBorn(), allCellarNames: true);

  /// Refuses a name this layer keeps in the record: the record is written
  /// from the caller's map plus these names, so a caller's value could only
  /// replace the layer's own, and a plaintext object marked encrypted could
  /// not be read.
  void refuseOwnNames(String key, Map<String, String> metadata) =>
      refuseOwnMetadataNames(
        metadata,
        encryptedMetadataNames,
        key: key,
        layer: 'EncryptedBackend',
      );

  /// [entry] with the information [info].
  ObjectEntry entryWith(ObjectEntry entry, ObjectInfo? info) => ObjectEntry(
    key: entry.key,
    storedBytes: entry.storedBytes,
    lastModified: entry.lastModified,
    info: info,
  );

  /// The metadata names this layer writes on an encrypted object, built through
  /// the encrypted object metadata spec: a name the spec does not list is
  /// refused.
  Map<String, String> ownNames(Map<String, String> names) => {
    for (final entry in buildRecord(
      encryptedObjectMetadata2_0,
      names,
    ).map.entries)
      entry.key: entry.value! as String,
  };

  /// The layer's names a replace of [head]'s object carries forward, built
  /// through the spec: an old object's names come out as the 2.0.0 names.
  Map<String, String> layerNames(Map<String, String> head) =>
      ownNames(encryptedLayerNames(head, _storeBorn()));

  /// Resolve the chunk geometry (plaintext size + chunk count) of the
  /// encrypted object at [key]. [info] is the INNER head — `info.size`
  /// is the ciphertext size.
  ///
  /// Truth chain:
  /// 1. The file header's `originalSize`, when > 0 (buffered writes).
  /// 2. Derived from the ciphertext length and the header's chunk size,
  ///    which every streamed object is read by. The framing is
  ///    header + N×(chunk + MAC) with a short final unit, so the length
  ///    determines the geometry exactly. (This is why
  ///    ObjectEncryptor.parseHeader's chunkSize and nonce must be final at
  ///    stream start — only the size may be provisional.)
  Future<
    ({
      int originalSize,
      int chunkCount,
      int chunkSize,
      int headerSize,
      Uint8List nonce,
    })
  >
  geometry(String key, ObjectInfo info) async {
    final headerBytes = await _inner.readRange(
      key,
      start: 0,
      length: _encryptor.headerSize,
    );
    final header = _encryptor.parseHeader(headerBytes);
    if (header.originalSize == 0 &&
        info.size <= header.headerSize &&
        !namesEmpty(info)) {
      throw CorruptedObjectError(key, cause: cutToHeader);
    }
    final geometry = resolveEncryptedGeometry(
      headerOriginalSize: header.originalSize,
      headerChunkSize: header.chunkSize,
      headerChunkCount: header.chunkCount,
      headerSize: header.headerSize,
      storedSize: info.size,
      macSize: _encryptor.chunkMacSize,
    );
    if (geometry == null) {
      throw CorruptedObjectError(key, cause: cutToHeader);
    }
    return (
      originalSize: geometry.originalSize,
      chunkCount: geometry.chunkCount,
      chunkSize: header.chunkSize,
      headerSize: header.headerSize,
      nonce: header.nonce,
    );
  }
}
