import 'dart:typed_data';

import 'package:cellar/src/contract/backend_capabilities.dart';
import 'package:cellar/src/contract/capabilities/durable_point.dart';
import 'package:cellar/src/contract/capabilities/object_materializer.dart';
import 'package:cellar/src/contract/capabilities/object_mover.dart';
import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/contract/list_page.dart';
import 'package:cellar/src/contract/materialized_object.dart';
import 'package:cellar/src/contract/object_info.dart';
import 'package:cellar/src/contract/object_seal.dart';
import 'package:cellar/src/contract/storage_backend.dart';
import 'package:cellar/src/contract/storage_notice.dart';
import 'package:cellar/src/decorators/encrypted/encrypted_backend.dart';
import 'package:cellar/src/decorators/encrypted/format/encrypted_format.dart'
    show readEncryptedFormatMark;
import 'package:cellar/src/decorators/encrypted/format/encrypted_ladder.dart'
    show isBareEncrypted;
import 'package:cellar/src/decorators/encrypted/store/encrypted_names.dart'
    show
        callerMetadata,
        encryptedLayerNames,
        isEncryptedRecord,
        namedOriginalSize;
import 'package:cellar/src/decorators/encrypted/sealed/seal_grant.dart';
import 'package:cellar/src/decorators/encrypted/sealed/seal_problem.dart';
import 'package:cellar/src/decorators/encrypted/store/sealed_objects.dart'
    show sealOf;
import 'package:cellar/src/decorators/forwarding/forwarding_backend.dart';
import 'package:cellar/src/foundation/callbacks.dart';
import 'package:cellar/src/rules/key_validation.dart' show isStateKey;
import 'package:cellar/src/rules/reserved_metadata.dart'
    show isEncryptionFamilyName, isEncryptionHintName;

/// A store that an encryption layer wrote to, opened with none: the stored
/// bytes of an encrypted object are never handed out as its content.
///
/// A read of an object whose record says it is encrypted throws
/// [EncryptionKeyMissingError], and so do [copy] and a move, since the keys of
/// the two places may differ and the destination could then never be decrypted.
/// `head` and the listings answer with [ObjectInfo.encrypted] true and the
/// stored size. A delete, a write over the key and a materialize with
/// `decrypt: false` work, as does every call on an unencrypted object.
///
/// An object whose record the store cannot read may be encrypted, and only an
/// encryptor could tell: a read, a copy, a move and a metadata change of it
/// throw [CorruptedRecordError], an unencrypted object's too.
///
/// Each read costs one `head` more than a read of [inner]. The record is the
/// one the head found, so an object that another instance replaces between the
/// head and the read is judged by the version before. A move is not where the
/// store can judge the record it moves.
final class LockedBackend extends ForwardingBackend
    implements ObjectMaterializer {
  /// Guards [inner], a store whose encryption mark says it was born at the
  /// format [_storeBorn].
  LockedBackend(super.inner, {required this._storeBorn}) {
    // The guard keeps the keys and the commits of [inner], so its point holds
    // for both, and a move to another device has it reached.
    final point = durablePointOf(inner);
    if (point != null) offerDurablePoint(this, point);
  }

  /// The birth the store's encryption mark states: it says whether the bare
  /// name of the older layout marks an encrypted object.
  final int _storeBorn;

  /// [raw], or a guard over it: what a bucket with no encryption layer opens
  /// [bucket] on. A store that holds the layer's mark is guarded, and so is
  /// every bucket of a cellar that seals others ([sealsOthers]). Any other
  /// store is read as it is: nothing says that it holds a sealed object, and
  /// a guard costs a look at the record before each read. The mark is read
  /// once, here, so one that appears later counts from the next open.
  ///
  /// A mark that cannot be read does not fail the open: the guard then reads
  /// both layouts' names, which refuses the most. A stack that brings its own
  /// encryption layer decrypts by itself and is left as it is.
  static Future<StorageBackend> over(
    StorageBackend raw, {
    required String bucket,
    required void Function(StorageNotice notice)? onNotice,
    bool sealsOthers = false,
  }) async {
    if (raw.capabilities.encryption || _decrypts(raw)) return raw;
    int born;
    String notice;
    try {
      final mark = await readEncryptedFormatMark(raw);
      // The bare names are the application's own in a store with no mark.
      if (!mark.present) {
        return sealsOthers ? LockedBackend(raw, storeBorn: 2) : raw;
      }
      born = mark.born;
      notice =
          'cellar: the bucket "$bucket" was opened with encryption before, and '
          'this cellar has none: a read of an object that is stored encrypted '
          'throws EncryptionKeyMissingError';
    } on StorageError catch (error) {
      born = 1;
      notice =
          'cellar: the encryption mark of the bucket "$bucket" cannot be read, '
          'and this cellar has no encryption: a read of an object that is '
          'stored encrypted throws EncryptionKeyMissingError. The mark: $error';
    }
    if (onNotice != null) {
      tell(() => onNotice(StorageNotice(notice, bucket: bucket)));
    }
    return LockedBackend(raw, storeBorn: born);
  }

  /// The type of the backend the application gave or chose, for an error that
  /// says what [backend] cannot do: a guard is no name it knows.
  static String nameOf(StorageBackend backend) =>
      (backend is LockedBackend ? backend.inner : backend).runtimeType
          .toString();

  static bool _decrypts(StorageBackend backend) => switch (backend) {
    EncryptedBackend() => true,
    ForwardingBackend(:final inner) => _decrypts(inner),
    _ => false,
  };

  @override
  String get disposeLabel => 'LockedBackend';

  @override
  BackendCapabilities get capabilities => _capabilities;

  late final BackendCapabilities _capabilities = () {
    final of = inner.capabilities;
    return BackendCapabilities(
      volumes: of.volumes,
      mover: switch (of.mover) {
        final MetadataRewritingMover mover => _LockedRewritingMover(
          this,
          mover,
        ),
        final mover? => _LockedMover(this, mover),
        null => null,
      },
      storedBytes: of.storedBytes,
      conditions: of.conditions,
      encryption: of.encryption,
      otherWriters: of.otherWriters,
      verifier: of.verifier,
      materializer: of.materializer == null ? null : this,
      persistence: of.persistence,
      leftovers: of.leftovers,
      ageStamps: of.ageStamps,
      clearer: of.clearer,
      keyLocks: of.keyLocks,
      storeAccess: of.storeAccess,
    );
  }();

  bool _isEncrypted(ObjectInfo info) =>
      info.encrypted ||
      _isSealed(info) ||
      isEncryptedRecord(info.metadata, _storeBorn) && !_isStoredPlain(info);

  /// Whether [info] has a name that the encryption layer alone writes, a later
  /// build's too. A hint alone does not make an object a sealed one.
  static bool _isSealed(ObjectInfo info) => _namesSeal(info.metadata);

  static bool _namesSeal(Map<String, String> metadata) => metadata.keys.any(
    (name) => isEncryptionFamilyName(name) && !isEncryptionHintName(name),
  );

  /// Whether [info] is an unencrypted object that an earlier build named
  /// encrypted: it copied an encrypted one to a place that does not encrypt,
  /// and kept the names. The object is exactly as long as the plaintext they
  /// name, and a ciphertext is longer by its header at least.
  bool _isStoredPlain(ObjectInfo info) =>
      isBareEncrypted(info.metadata, _storeBorn) &&
      namedOriginalSize(info.metadata, _storeBorn) == '${info.size}';

  /// Throws when the record of [info] cannot be read.
  static void _refuseDamaged(ObjectInfo info) {
    if (info is! UnboundObjectInfo || !info.damaged) return;
    throw CorruptedRecordError(
      info.key,
      cause:
          'the metadata of the object is damaged, and this bucket holds '
          'encrypted objects: open the cellar with its encryption, take the '
          'stored bytes with materialize(decrypt: false), or write the object '
          'again',
    );
  }

  /// Throws unless the object at [key] may be read or copied as it is stored.
  Future<void> _refuseEncrypted(String key) async {
    if (isStateKey(key)) return;
    final info = await inner.head(key);
    if (info == null) throw ObjectNotFoundError(key);
    _refuseDamaged(info);
    if (_isEncrypted(info)) throw EncryptionKeyMissingError(key);
  }

  @override
  Future<Uint8List> read(String key) async {
    checkNotDisposed();
    await _refuseEncrypted(key);
    return inner.read(key);
  }

  @override
  Stream<List<int>> readStream(String key) {
    checkNotDisposed();
    return _readStream(key);
  }

  Stream<List<int>> _readStream(String key) async* {
    await _refuseEncrypted(key);
    yield* inner.readStream(key);
  }

  @override
  Future<Uint8List> readRange(
    String key, {
    required int start,
    required int length,
  }) async {
    checkNotDisposed();
    await _refuseEncrypted(key);
    return inner.readRange(key, start: start, length: length);
  }

  /// The seal the record of [info] describes, or null when it has none that
  /// this build can read.
  static ObjectSeal? _sealOf(ObjectInfo info) {
    try {
      final entry = SealEntry.of(info.metadata);
      return entry == null ? null : sealOf(entry);
    } on SealProblem {
      return null;
    }
  }

  ObjectInfo _seen(ObjectInfo info) => _isEncrypted(info)
      ? info.copyWith(encrypted: true, seal: _sealOf(info))
      : _isStoredPlain(info)
      ? info.copyWith(
          metadata: callerMetadata(
            info.metadata,
            _storeBorn,
            allCellarNames: false,
          ),
        )
      : info;

  ObjectEntry _seenEntry(ObjectEntry entry) => switch (entry.info) {
    final info? => ObjectEntry(
      key: entry.key,
      storedBytes: entry.storedBytes,
      lastModified: entry.lastModified,
      info: _seen(info),
    ),
    null => entry,
  };

  @override
  Future<ObjectInfo?> head(String key) async {
    checkNotDisposed();
    final info = await inner.head(key);
    return info == null ? null : _seen(info);
  }

  @override
  Stream<ObjectEntry> walk(String prefix, {bool withInfo = false}) {
    checkNotDisposed();
    final entries = inner.walk(prefix, withInfo: withInfo);
    return withInfo ? entries.map(_seenEntry) : entries;
  }

  @override
  Future<ListPage> listPage(
    String prefix, {
    String? cursor,
    required int limit,
    bool withInfo = false,
  }) async {
    checkNotDisposed();
    final page = await inner.listPage(
      prefix,
      cursor: cursor,
      limit: limit,
      withInfo: withInfo,
    );
    if (!withInfo) return page;
    return ListPage(
      entries: [for (final entry in page.entries) _seenEntry(entry)],
      cursor: page.cursor,
    );
  }

  @override
  Future<void> copy(String sourceKey, String destKey) async {
    checkNotDisposed();
    await _refuseEncrypted(sourceKey);
    return inner.copy(sourceKey, destKey);
  }

  /// How often a metadata change without a condition starts over when the
  /// object changes under it.
  static const int _replaceAttempts = 3;

  /// Replaces the metadata and keeps the names the encryption layer wrote:
  /// without them the object would pass for an unencrypted one afterwards.
  @override
  Future<void> replaceMetadata(
    String key, {
    String? contentType,
    Map<String, String> metadata = const {},
    String? ifMatch,
  }) async {
    checkNotDisposed();
    for (var attempt = 1; ; attempt++) {
      final info = await inner.head(key);
      if (info != null) _refuseDamaged(info);
      final locked = info != null && _isEncrypted(info);
      try {
        return await inner.replaceMetadata(
          key,
          contentType: contentType,
          metadata: {
            ...metadata,
            if (info != null)
              for (final MapEntry(:key, :value) in info.metadata.entries)
                if (isEncryptionFamilyName(key)) key: value,
            if (locked && !_isSealed(info))
              ...encryptedLayerNames(info.metadata, _storeBorn),
          },
          ifMatch:
              ifMatch ?? (inner.capabilities.conditions ? info?.etag : null),
        );
      } on PreconditionFailedError catch (error, stack) {
        if (ifMatch != null) Error.throwWithStackTrace(error, stack);
        // Never written without a condition in the end: the record of another
        // version could take the seal entry of a sealed object away, and with
        // it the object's content.
        if (attempt >= _replaceAttempts) {
          Error.throwWithStackTrace(
            WriteBusyError(key, cause: 'the object kept being replaced'),
            stack,
          );
        }
      }
    }
  }

  @override
  Future<MaterializedObject> materialize(
    String key, {
    bool decrypt = true,
    bool privateCopy = false,
  }) async {
    checkNotDisposed();
    if (decrypt) await _refuseEncrypted(key);
    return inner.capabilities.materializer!.materialize(
      key,
      decrypt: decrypt,
      privateCopy: privateCopy,
    );
  }

  @override
  Future<MaterializedObject> materializeStream(
    Stream<List<int>> stream, {
    required String key,
  }) async {
    checkNotDisposed();
    return inner.capabilities.materializer!.materializeStream(stream, key: key);
  }

  void _checkForMover() => checkNotDisposed();
}

final class _LockedMover implements ObjectMover {
  _LockedMover(this._backend, this._inner);

  final LockedBackend _backend;
  final ObjectMover _inner;

  @override
  Future<void> move(String sourceKey, String destKey) async {
    _backend._checkForMover();
    await _backend._refuseEncrypted(sourceKey);
    return _inner.move(sourceKey, destKey);
  }
}

/// The mover over a store that shows the record inside its move: an object that
/// another writer sealed after the guard's look is not moved, since its seal
/// opens at its own place alone.
final class _LockedRewritingMover implements MetadataRewritingMover {
  _LockedRewritingMover(this._backend, this._inner);

  final LockedBackend _backend;
  final MetadataRewritingMover _inner;

  @override
  Future<void> move(String sourceKey, String destKey) =>
      moveRewritingMetadata(sourceKey, destKey, (metadata) => metadata);

  @override
  Future<void> moveRewritingMetadata(
    String sourceKey,
    String destKey,
    Map<String, String> Function(Map<String, String> sourceMetadata) rewrite,
  ) async {
    _backend._checkForMover();
    await _backend._refuseEncrypted(sourceKey);
    return _inner.moveRewritingMetadata(sourceKey, destKey, (metadata) {
      if (LockedBackend._namesSeal(metadata)) {
        throw EncryptionKeyMissingError(sourceKey);
      }
      return rewrite(metadata);
    });
  }
}
