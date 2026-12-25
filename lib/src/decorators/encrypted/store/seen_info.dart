import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/contract/list_page.dart';
import 'package:cellar/src/contract/object_info.dart';
import 'package:cellar/src/contract/storage_backend.dart';
import 'package:cellar/src/decorators/encrypted/cellar_encryption.dart';
import 'package:cellar/src/decorators/encrypted/encrypted_geometry.dart';
import 'package:cellar/src/decorators/encrypted/format/encrypted_ladder.dart'
    show isBareEncrypted;
import 'package:cellar/src/decorators/encrypted/object_encryptor.dart';
import 'package:cellar/src/decorators/encrypted/store/encrypted_names.dart';
import 'package:cellar/src/decorators/encrypted/store/sealed_objects.dart';
import 'package:cellar/src/encryption/encryption_mode.dart';
import 'package:cellar/src/format/specs/encryption/format_1_0.dart'
    show encryptedName1_0;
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
    required this._sealed,
    required this._legacy,
    required this._mode,
    required this._storeBorn,
  });
  final StorageBackend _inner;
  final SealedObjects _sealed;
  final LegacyEncryption? _legacy;
  final EncryptionMode _mode;

  ObjectEncryptor get _encryptor => _legacy!.encryptor;

  /// The store's birth, read once the opening step has run.
  final int Function() _storeBorn;

  /// How often [head] starts over when the object changes under it.
  static const int _headAttempts = 4;

  /// The inner backend's record of [key], or null when there is no object: what
  /// every step of the layer judges the object by. A record that proves nothing
  /// is judged by the sizes it names where they decide ([judgedBySizes]), else
  /// by the bytes ([judged]), with one read of the header's length; the etag and
  /// the bytes are of one version.
  ///
  /// With [proven] a claim that only its sizes support is asked of the bytes
  /// too: for a caller that writes the answer into the store.
  Future<ObjectInfo?> head(String key, {bool proven = false}) async {
    for (var attempt = 0; attempt < _headAttempts; attempt++) {
      final info = await _inner.head(key);
      if (info == null) return null;
      final settled = judgedBySizes(info);
      final asksBytes = proven && _legacy != null;
      if (settled != null && !(asksBytes && claims(settled))) return settled;
      final seen = await judgedByHeader(info);
      if (seen != null) return seen;
    }
    throw ReadError(key, cause: 'the object kept being replaced');
  }

  /// The birth [info]'s bare names are read at. A file-system record of an
  /// earlier build counts whatever the store's: that build writes into a store
  /// of this one too.
  int _bornOf(ObjectInfo info) => info is UnboundObjectInfo ? 1 : _storeBorn();

  /// Whether all that says [info] is encrypted is the bare name of an earlier
  /// build. That build copied and moved encrypted objects into places that do
  /// not encrypt, stored them plain and kept their names, so the name is a claim
  /// that is never believed over the bytes.
  bool claims(ObjectInfo info) =>
      !isSealed(info) && isBareEncrypted(info.metadata, _bornOf(info));

  /// Whether [info]'s record has a seal entry. Such an object is sealed also
  /// when the store cannot say that the record is of its body: its chunks
  /// decide. Throws when the record holds a name of the family that this build
  /// does not know, sealed or not.
  bool isSealed(ObjectInfo info) => _sealed.isSealed(info);

  /// Refuses a read of [info]'s object, which is not sealed, when nothing of it
  /// may be handed out: an old encrypted object with no reader for it, and a
  /// plain one in a bucket that holds encrypted ones only.
  void refuseUnreadable(ObjectInfo info) {
    if (isOldEncrypted(info)) {
      if (_legacy != null) return;
      throw UnsupportedEncryptionError(
        info.key,
        reason: UnsupportedEncryptionReason.legacyNotGiven,
      );
    }
    if (_mode == EncryptionMode.required) throw PlainObjectError(info.key);
  }

  /// [info], which is not sealed, judged with no reader of old objects, so by
  /// its record and its size alone. A body exactly as long as the plaintext its
  /// bare names tell is plain; any other claim stands.
  ObjectInfo _judgedWithoutReader(ObjectInfo info) {
    if (claims(info)) {
      final named = namedOriginalSize(info.metadata, _bornOf(info));
      return named == '${info.size}' ? _judgedPlain(info) : info;
    }
    _refuseDamaged(info);
    return info;
  }

  /// Refuses an object whose record is there and cannot be read: it may have
  /// been a sealed one, so its bytes are never taken for plain content.
  static void _refuseDamaged(ObjectInfo info) {
    if (info is! UnboundObjectInfo || !info.damaged) return;
    throw CorruptedMetadataError(
      info.key,
      cause:
          'the metadata of the object is damaged, and the object may be '
          'encrypted: take the stored bytes with materialize(decrypt: false), '
          'or write the object again',
    );
  }

  /// [info] when no byte is needed to know what it is, null when the bytes must
  /// say. A record that describes its body is believed, but for a bare claim.
  /// The claim names the size of the plaintext, and a ciphertext is longer than
  /// that by its header at least: an object of just that size is plain. A longer
  /// one is taken as the claim says, unless its record does not describe it.
  ObjectInfo? judgedBySizes(ObjectInfo info) {
    if (isSealed(info)) return info;
    if (_legacy == null) return _judgedWithoutReader(info);
    final described = info is! UnboundObjectInfo;
    if (!claims(info)) return described ? info : null;
    final named = int.tryParse(
      namedOriginalSize(info.metadata, _bornOf(info)) ?? '',
    );
    if (named == null || named < 0) return null;
    if (named == info.size) return _judgedPlain(info);
    return described && info.size > named ? info : null;
  }

  /// [info] judged by the header it reads, or null when the key holds another
  /// version by then.
  Future<ObjectInfo?> judgedByHeader(ObjectInfo info) async {
    var first = Uint8List(0);
    if (info.size >= _encryptor.headerSize) {
      try {
        first = await _inner.readRange(
          info.key,
          start: 0,
          length: _encryptor.headerSize,
        );
      } on ObjectNotFoundError {
        return null;
      }
      if ((await _inner.head(info.key))?.etag != info.etag) return null;
    }
    return judged(info, first);
  }

  /// [info], whose record proves nothing, as the [first] bytes of its body show
  /// it: bytes that begin with a header the encryptor accepts are an encrypted
  /// object, any others a plain one, whatever the record says. A plain object
  /// that happens to begin with a header is then taken for encrypted, and its
  /// read fails.
  ///
  /// The answer's metadata holds the caller's names of the record, and the
  /// layer's as the bytes give them: the plaintext size comes from the header
  /// and the stored length. Only the question whether a header and nothing more
  /// is an empty object is answered by the record.
  ///
  /// One record keeps its word over bytes with no header: one that names a body
  /// of another size and says that body is encrypted. The bytes may be what is
  /// left of the ciphertext, so the object stays an encrypted one, and its read
  /// is the damage it is.
  ObjectInfo judged(ObjectInfo info, Uint8List first) {
    final born = _bornOf(info);
    final said = isEncryptedRecord(info.metadata, born);
    final named = namedOriginalSize(info.metadata, born);
    final encrypted =
        first.length >= _encryptor.headerSize && _encryptor.isEncrypted(first);
    if (info is UnboundObjectInfo) {
      if (!encrypted &&
          info.namesAnotherBody &&
          info.metadata[metaEncrypted] == 'true') {
        return info.copyWith(recordStands: true);
      }
      // A claim with no size over plain bytes may be the object's own record,
      // copied with it, so it proves no earlier object.
      final proven = encrypted ? !said : said && named != null;
      if (proven && (info.contentType != null || info.metadata.isNotEmpty)) {
        info.tellStale?.call();
      }
    }
    if (!encrypted) {
      _refuseDamaged(info);
      return _judgedPlain(info);
    }
    final size = _geometryOf(
      info.key,
      first,
      storedSize: info.size,
      namesEmpty: _namesEmpty(info, born),
    ).originalSize;
    final metadata = {
      ...callerMetadata(info.metadata, born, allCellarNames: false),
      metaEncrypted: 'true',
      metaOriginalSize: '$size',
    };
    if (info is! UnboundObjectInfo) return info.copyWith(metadata: metadata);
    return info.copyWith(
      metadata: metadata,
      recordStands:
          isEncryptedRecord(info.metadata, _storeBorn()) &&
          (named == null || named == '$size'),
    );
  }

  /// [info] as a plain object: the caller's names of its record alone.
  ObjectInfo _judgedPlain(ObjectInfo info) {
    final caller = callerMetadata(
      info.metadata,
      _bornOf(info),
      allCellarNames: false,
    );
    final metadata = {
      ...caller,
      // The bare name a plain object keeps is its caller's own.
      if (caller.containsKey(encryptedName1_0)) metaEncrypted: 'false',
    };
    if (info is! UnboundObjectInfo) return info.copyWith(metadata: metadata);
    return info.copyWith(
      metadata: metadata,
      recordStands: !isEncryptedRecord(info.metadata, 1),
    );
  }

  /// [info] as the plain object its bytes showed it to be.
  ObjectInfo asPlain(ObjectInfo info) => _judgedPlain(info);

  /// The plaintext size the record of the old object [info] names, or null.
  int? namedSizeOf(ObjectInfo info) =>
      int.tryParse(namedOriginalSize(info.metadata, _bornOf(info)) ?? '');

  /// The marker a plain object needs beside the caller's [metadata]: one whose
  /// caller says the bare `encrypted` gets the name that says it is not, so no
  /// store reads it as an old encrypted object. None for a sealed [info].
  Map<String, String> plainMark(
    ObjectInfo? info,
    Map<String, String> metadata,
  ) => {
    if (metadata.containsKey(encryptedName1_0) &&
        !(info != null && isSealed(info)))
      metaEncrypted: 'false',
  };

  /// Writes on the object [info] describes, as [head] judged it, the record that
  /// is true of it, and nothing else of it changes but its etag. For an object
  /// whose stored record is not: an inner copy or move would carry that one, and
  /// it would be a record of its body then.
  Future<void> settle(ObjectInfo info) => _inner.replaceMetadata(
    info.key,
    contentType: info.contentType,
    metadata: info.metadata,
    ifMatch: _inner.capabilities.conditions ? info.etag : null,
  );

  /// Whether [info] is encrypted in the older format, by its record.
  bool isOldEncrypted(ObjectInfo info) =>
      !isSealed(info) && isEncryptedRecord(info.metadata, _storeBorn());

  /// Whether the plaintext size of [info] comes from a header read: an
  /// encrypted object whose metadata names no size.
  bool needsHeader(ObjectInfo info) =>
      _legacy != null &&
      isOldEncrypted(info) &&
      _namedSize(info, strict: true) == null;

  /// Whether the metadata of the encrypted object [info] names a plaintext of
  /// no bytes. Only such an object may end at its header: with no size named, a
  /// header alone is a ciphertext that was cut.
  bool namesEmpty(ObjectInfo info) => _namesEmpty(info, _storeBorn());

  /// [namesEmpty] in a store born at [storeBorn]. The bare name with no size is
  /// the first of the two commits an earlier build made of a streamed object:
  /// its ciphertext is whole, so a header alone there is an empty object.
  bool _namesEmpty(ObjectInfo info, int storeBorn) =>
      _namedSizeOf(info, storeBorn, strict: false) == 0 ||
      isBareEncrypted(info.metadata, storeBorn) &&
          namedOriginalSize(info.metadata, storeBorn) == null &&
          info.metadata[metaEncryptionChunkSize] == null;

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
    if (isSealed(info)) return _sealed.describe(info);
    if (!isOldEncrypted(info)) {
      return info.copyWith(metadata: _callerOf(info.metadata));
    }
    // The plaintext size follows from the encryptor's own sizes, so without a
    // reader the stored size is what there is to say.
    if (_legacy == null) return _asSeen(info, size: info.size);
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
  int? _namedSize(ObjectInfo info, {required bool strict}) =>
      _namedSizeOf(info, _storeBorn(), strict: strict);

  int? _namedSizeOf(ObjectInfo info, int storeBorn, {required bool strict}) {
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
        {
          ...encryptedMetadataNames,
          ...metadata.keys.where(isEncryptionFamilyName),
        },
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
    return _geometryOf(
      key,
      headerBytes,
      storedSize: info.size,
      namesEmpty: namesEmpty(info),
    );
  }

  /// [geometry] of an object of [storedSize] bytes from its [headerBytes].
  ({
    int originalSize,
    int chunkCount,
    int chunkSize,
    int headerSize,
    Uint8List nonce,
  })
  _geometryOf(
    String key,
    Uint8List headerBytes, {
    required int storedSize,
    required bool namesEmpty,
  }) {
    final header = _encryptor.parseHeader(headerBytes);
    if (header.originalSize == 0 &&
        storedSize <= header.headerSize &&
        !namesEmpty) {
      throw CorruptedObjectError(key, cause: cutToHeader);
    }
    final geometry = resolveEncryptedGeometry(
      headerOriginalSize: header.originalSize,
      headerChunkSize: header.chunkSize,
      headerChunkCount: header.chunkCount,
      headerSize: header.headerSize,
      storedSize: storedSize,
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
