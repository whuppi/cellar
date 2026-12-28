import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/src/contract/backend_capabilities.dart';
import 'package:cellar/src/contract/capabilities/durable_point.dart';
import 'package:cellar/src/contract/capabilities/leftover_sweeper.dart';
import 'package:cellar/src/contract/capabilities/object_materializer.dart';
import 'package:cellar/src/contract/capabilities/object_mover.dart';
import 'package:cellar/src/contract/capabilities/store_clearer.dart';
import 'package:cellar/src/contract/capabilities/stored_bytes.dart';
import 'package:cellar/src/contract/capabilities/stored_entries.dart';
import 'package:cellar/src/contract/dispose_guard.dart';
import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/contract/list_page.dart';
import 'package:cellar/src/contract/materialized_object.dart';
import 'package:cellar/src/contract/object_info.dart';
import 'package:cellar/src/contract/storage_backend.dart';
import 'package:cellar/src/contract/write_options.dart';
import 'package:cellar/src/decorators/encrypted/cellar_encryption.dart';
import 'package:cellar/src/decorators/encrypted/store/encrypted_opening.dart';
import 'package:cellar/src/decorators/encrypted/store/encrypted_reads.dart';
import 'package:cellar/src/decorators/encrypted/store/encrypted_writes.dart';
import 'package:cellar/src/decorators/encrypted/store/sealed_objects.dart';
import 'package:cellar/src/decorators/encrypted/store/sealed_transfers.dart';
import 'package:cellar/src/decorators/encrypted/store/seen_info.dart';
import 'package:cellar/src/decorators/encrypted/store/shared_plaintext.dart';
import 'package:cellar/src/encryption/encryption_mode.dart';
import 'package:cellar/src/foundation/key_queue.dart';
import 'package:cellar/src/rules/key_validation.dart' show isStateKey;
import 'package:meta/meta.dart';

/// Wraps a [StorageBackend] so that objects are sealed and opened by a
/// [CellarEncryption], as the bucket of a name.
///
/// What a write does without being told, and whether an unencrypted object is
/// read, is the bucket's [EncryptionMode]:
/// - `encrypt: true` → sealed (fails when the application has no wrapping key)
/// - `encrypt: false` → plain, or an [ArgumentError] in a `required` bucket
/// - `encrypt: null` → plain in an `onRequest` bucket, else sealed
///
/// The name of the bucket and the object's storage key are bound into every
/// wrapped data key. A store that is opened under another name reads none of its
/// sealed objects.
///
/// ## Read behavior
///
/// The record stored with an object says whether it is sealed. A read needs no
/// [WriteOptions]. Cellar's own records are plain in every mode. Their names
/// begin with `.cellar-` in the last part of the key, and no key that a `Cellar`
/// or a `StorageScope` takes can be one. When you call this backend yourself,
/// give it no such key: it takes the object for a record and stores it plain.
///
/// ## Streaming
///
/// `writeStream` and `readStream` hold about one chunk in memory at a time,
/// whatever the size of the object. `write` and `read` hold the whole object.
///
/// ## Operations on one storage key at the same time
///
/// Every change of one storage key runs inside a queue for it: `write`,
/// `replaceMetadata`, `delete`, `copy` and `move`. A streamed write holds no
/// queue while its stream runs: it commits once, when the stream ends, and the
/// last commit wins. `deletePrefix` takes no queue: a write that it crosses
/// ends as the inner backend's own write does.
///
/// The store is born 2 only when a complete walk finds nothing but cellar's own
/// state records, and born 1 otherwise. A clear or a delete of everything writes
/// the mark again before it returns, and throws when it cannot; the layer then
/// writes it before its next change.
///
/// A read sees one object. A sealed one is decrypted with the one wrapped data
/// key its record holds, and a chunk of another version fails its check; an
/// unencrypted one is read between two equal heads. A read whose object changed
/// under it starts over while no byte was handed out, a bounded number of
/// times, and fails with a [ReadError] after that.
///
/// ## Conditions
///
/// `ifAbsent`, `ifMatch` and the etags of `ObjectInfo` are the inner
/// backend's, and this layer offers conditions when it does. An encrypted
/// streamed write is one commit of the inner backend: the condition is on it,
/// and the etag a caller reads afterwards is the one the write made.
//
// DESIGN NOTES.
//
// 1. The plaintext size of a sealed object follows from its stored length and
//    the chunk size in its record, so a streamed write is one commit, and head
//    and list read no byte.
//
// 2. The object's record decides whether it is sealed: a sealed body carries no
//    mark of its own. A body copied into another store without its record is
//    therefore not recognised, and nobody can open it.
//
// 3. A copy or a move seals the same data key in a new grant, and the stored
//    bytes go as they are, when the wrapping key of the destination is the one
//    that opened the source's grant. A copy of an object onto its own place does
//    so too, also when the wrapping key has changed since. A copy or a move to
//    another place with another wrapping key writes the content again with a new
//    data key: a holder of the source's wrapping key can know the old one.
final class EncryptedBackend
    with DisposeGuard
    implements StorageBackend, StoredEntries {
  /// Wraps `inner` so that objects are sealed and opened by `encryption`, as
  /// the bucket named `bucket`.
  ///
  /// `capabilities.materializer` decrypts an object into a file that
  /// [plaintextStore] makes. Give one that no backup takes: a
  /// `FileSystemBackend` in a cache folder, with `excludeFromBackup: true`.
  /// Without one, `inner` makes the file, in the bucket's own folder. A file
  /// that a crash left goes at the first operation of the next backend over the
  /// same stores, or at a sweep of `capabilities.leftovers`.
  ///
  /// Throws [ArgumentError] for a `mode` of [EncryptionMode.none], and for a
  /// [plaintextStore] whose `capabilities.materializer` is null: a decrypted
  /// handle is made by the store, so the store must be able to hand one out.
  /// The first operation fails with a [StateError] when a cipher does not pass
  /// its self-test.
  EncryptedBackend({
    required this._inner,
    required this._bucket,
    required this._encryption,
    this._mode = EncryptionMode.required,
    StorageBackend? plaintextStore,
  }) : _plaintextStore = plaintextStore,
       _plaintextMaterializer = _materializerOfPlaintextStore(plaintextStore) {
    if (_mode == EncryptionMode.none) {
      throw ArgumentError.value(
        _mode,
        'mode',
        'is a bucket with no encryption layer',
      );
    }
    // Every commit of this layer is the inner store's.
    final point = durablePointOf(_inner);
    if (point != null) offerDurablePoint(this, point);
  }

  late final EncryptedOpening _opening = EncryptedOpening(
    inner: _inner,
    plaintextStore: _plaintextStore,
    ciphers: [_encryption.cipher, ..._encryption.alsoReads],
    checkNotDisposed: checkNotDisposed,
  );
  late final SealedObjects _sealed = SealedObjects(
    inner: _inner,
    bucket: _bucket,
    cipher: _encryption.cipher,
    wrappingKeys: _encryption.wrappingKeys,
    chunkExponent: _encryption.chunkExponent,
    alsoReads: _encryption.alsoReads,
  );
  late final SeenInfo _seen = SeenInfo(
    inner: _inner,
    sealed: _sealed,
    encryptorFormat: _encryption.encryptorFormat,
    mode: _mode,
    storeBorn: () => _opening.storeBorn,
  );
  late final EncryptedReads _reads = EncryptedReads(
    sealed: _sealed,
    encryptorFormat: _encryption.encryptorFormat,
    opening: _opening,
    seen: _seen,
    checkNotDisposed: checkNotDisposed,
    inner: _inner,
  );
  late final EncryptedWrites _writes = EncryptedWrites(
    sealed: _sealed,
    transfers: SealedTransfers(
      inner: _inner,
      sealed: _sealed,
      seen: _seen,
      reads: _reads,
    ),
    opening: _opening,
    seen: _seen,
    checkNotDisposed: checkNotDisposed,
    mode: _mode,
    queue: _queue,
    inner: _inner,
  );
  late final PlaintextFiles _files = PlaintextFiles(
    opening: _opening,
    reads: _reads,
    seen: _seen,
    checkNotDisposed: checkNotDisposed,
    inner: _inner,
    plaintextMaterializer: _plaintextMaterializer,
  );

  /// The name of the bucket every wrapped data key of this layer is bound to.
  @internal
  String get bucket => _bucket;

  /// The store the layer decrypts handles into, or null without one.
  final StorageBackend? _plaintextStore;

  /// The layer's opening step finished, run or running. Package-internal: the
  /// facade waits for it at open.
  @internal
  Future<void> get openingDone => _opening.openingDone;

  static ObjectMaterializer? _materializerOfPlaintextStore(
    StorageBackend? cache,
  ) {
    if (cache == null) return null;
    final materializer = cache.capabilities.materializer;
    if (materializer == null) {
      throw ArgumentError.value(
        cache,
        'plaintextStore',
        'must offer capabilities.materializer: a decrypted handle is a handle '
            'of the cache entry',
      );
    }
    return materializer;
  }

  @override
  late final BackendCapabilities capabilities = BackendCapabilities(
    // The engine owns a volume's bytes and opens them in place, so cellar
    // does not encrypt them: the inner host is offered as it is.
    volumes: _inner.capabilities.volumes,
    // A sealed object moves with the inner mover, its data key sealed for the
    // new place; see [SealedTransfers.move].
    mover: switch (_inner.capabilities.mover) {
      final inner? => _EncryptedMover(this, inner),
      null => null,
    },
    // A size is the stored ciphertext's, as the inner backend reports it,
    // with the layer's own hidden mark left out as the scope leaves out the
    // bucket's records.
    storedBytes: switch (_inner.capabilities.storedBytes) {
      final inner? => _HiddenMarkStoredBytes(inner),
      null => null,
    },
    // A condition goes to the inner commit, and the etag a caller reads is
    // the inner object's: this layer changes no bytes between them.
    conditions: _inner.capabilities.conditions,
    encryption: true,
    // The commits are the inner backend's.
    otherWriters: _inner.capabilities.otherWriters,
    // The ciphertext is what the inner backend stores and checksums, so its
    // verifier checks the right bytes as it is.
    verifier: _inner.capabilities.verifier,
    // A handle of an unencrypted or raw object is the inner backend's, and a
    // decrypted one is a handle of a plaintext entry: both need the inner
    // backend (or the plaintext store) to hand out handles.
    materializer: switch (_inner.capabilities.materializer) {
      null => null,
      StoreFolderMaterializer() when _plaintextStore == null =>
        _FolderMaterializer(this),
      _ => _EncryptedMaterializer(this),
    },
    // The bytes live where the inner backend puts them.
    persistence: _inner.capabilities.persistence,
    // The leftovers are the inner backend's, and the decrypted files a crash
    // left in the plaintext store.
    leftovers: switch ((
      _inner.capabilities.leftovers,
      _plaintextStore?.capabilities.leftovers,
    )) {
      (final inner, null) => inner,
      (null, final plaintext) => plaintext,
      (final inner?, final plaintext?) => _BothSweepers(
        inner,
        plaintext,
        isDisposed: () => isDisposed,
      ),
    },
    // The age stamp is the inner record's: this layer changes neither the
    // key nor the etag of the object it describes.
    ageStamps: _inner.capabilities.ageStamps,
    // Clearing goes to the inner store's own clear; the layer also removes
    // its own mark and forgets its opening step.
    clearer: switch (_inner.capabilities.clearer) {
      final inner? => _EncryptedClearer(this, inner),
      null => null,
    },
    // The keys are the inner backend's keys: this layer changes the bytes only.
    keyLocks: _inner.capabilities.keyLocks,
    // The store is the inner backend's, so its access is too.
    storeAccess: _inner.capabilities.storeAccess,
  );

  final StorageBackend _inner;

  /// Holds a key across the steps of an operation that changes it in more
  /// than one call of `inner`.
  final KeyQueue _queue = KeyQueue();
  final String _bucket;
  final CellarEncryption _encryption;
  final EncryptionMode _mode;

  /// The plaintext store's materializer, null without a plaintext store.
  final ObjectMaterializer? _plaintextMaterializer;

  @override
  Future<void> write(
    String key,
    Uint8List bytes, [
    WriteOptions options = const WriteOptions(),
  ]) => _writes.write(key, bytes, options);

  @override
  Future<void> writeStream(
    String key,
    Stream<List<int>> byteStream, [
    WriteOptions options = const WriteOptions(),
  ]) => _writes.writeStream(key, byteStream, options);

  // ── Read ──

  @override
  Future<Uint8List> read(String key) => _reads.read(key);

  /// The bytes come from one read of the inner object, from its first byte to
  /// its last: the object stays the one it started on, whatever happens to the
  /// storage key meanwhile. When the first bytes and the object's record disagree on
  /// whether it is encrypted, the read may start over, always before the
  /// listener gets a byte.
  @override
  Stream<List<int>> readStream(String key) => _reads.readStream(key);

  /// A read of a range takes several calls of the inner backend, so the object
  /// can change between them. The read then starts over on the new object, and
  /// fails with a [ReadError] when the object keeps changing.
  ///
  /// In a sealed object every chunk proves that it belongs to the record that
  /// was read, so the record is read again only when a chunk or the end does not
  /// open. Any other object is read between two inner heads, which must have the
  /// same etag (on a backend with no etags, a record the same in all it says).
  /// A failure that comes with equal heads (a damaged chunk, a header that does
  /// not parse) is rethrown when a second attempt fails the same way.
  @override
  Future<Uint8List> readRange(
    String key, {
    required int start,
    required int length,
  }) => _reads.readRange(key, start: start, length: length);

  // ── Metadata ──

  @override
  Future<ObjectInfo?> head(String key) => _reads.head(key);

  @override
  Future<bool> exists(String key) => _reads.exists(key);

  // ── Delete ──

  @override
  Future<void> delete(String key, {String? ifMatch}) =>
      _writes.delete(key, ifMatch: ifMatch);

  @override
  Future<void> deletePrefix(String prefix) => _writes.deletePrefix(prefix);

  // ── List ──

  /// The entries of the inner backend, here and in [listPage]. An entry's
  /// [ObjectEntry.storedBytes] is what the inner backend stores, ciphertext
  /// included. With [withInfo], each entry's information is the one [head]
  /// answers: for an encrypted object the plaintext size, this layer's own
  /// metadata names removed, `encrypted` true. An object whose information
  /// cannot be read keeps its entry with a null info.
  @override
  Stream<ObjectEntry> walk(String prefix, {bool withInfo = false}) =>
      _reads.walk(prefix, withInfo: withInfo);

  @internal
  @override
  Stream<ObjectEntry> walkStored(String prefix) async* {
    checkNotDisposed();
    await _opening.ready(prefix);
    yield* _inner
        .walk(prefix, withInfo: true)
        .where((entry) => !_opening.hides(entry.key));
  }

  @override
  Future<ListPage> listPage(
    String prefix, {
    String? cursor,
    required int limit,
    bool withInfo = false,
  }) =>
      _reads.listPage(prefix, cursor: cursor, limit: limit, withInfo: withInfo);

  // ── Copy ──

  @override
  Future<void> copy(String sourceKey, String destKey) =>
      _writes.copy(sourceKey, destKey);

  // ── Metadata update ──

  @override
  Future<void> replaceMetadata(
    String key, {
    String? contentType,
    Map<String, String> metadata = const {},
    String? ifMatch,
  }) => _writes.replaceMetadata(
    key,
    contentType: contentType,
    metadata: metadata,
    ifMatch: ifMatch,
  );

  // ── Lifecycle ──

  @override
  String get disposeLabel => 'EncryptedBackend';

  @override
  Future<void> dispose() async {
    // Ownership rule: inner and plaintextStore are caller-provided, so
    // their creators dispose them — this layer only arms its own guard.
    markDisposed();
    _opening.dispose();
    _files.shared.clear();
    _sealed.dispose();
  }
}

/// Sweeps the inner store and the plaintext store. A layer that is disposed
/// during the first begins no sweep of the second. It does not wait for the
/// first: the store is the caller's, and may hold its call for ever. A call
/// that is under way in the caller's store is not one begun after the dispose.
final class _BothSweepers implements LeftoverSweeper {
  _BothSweepers(this._inner, this._plaintext, {required this.isDisposed});

  final LeftoverSweeper _inner;
  final LeftoverSweeper _plaintext;

  /// Whether the layer is disposed.
  final bool Function() isDisposed;

  /// A failure of the inner store does not keep the decrypted files: they are
  /// swept too before it is thrown.
  @override
  Future<void> sweep({DateTime? deletionNow}) async {
    try {
      await _inner.sweep(deletionNow: deletionNow);
    } finally {
      if (!isDisposed()) await _plaintext.sweep(deletionNow: deletionNow);
    }
  }
}

/// The inner backend's stored-bytes reports with cellar's hidden records left
/// out.
final class _HiddenMarkStoredBytes implements StoredBytesReporter {
  _HiddenMarkStoredBytes(this._inner);

  final StoredBytesReporter _inner;

  @override
  void Function() listen(void Function(StoredBytesReport report) onReport) {
    return _inner.listen((report) {
      switch (report) {
        case StoredBytesChanged():
          if (!isStateKey(report.key)) onReport(report);
        case StoredBytesChanging():
          if (!isStateKey(report.key)) onReport(report);
        case StoredBytesUnknown():
          onReport(report);
      }
    });
  }
}

/// Completes when [count] jobs wait in [backend]'s key queue on [key]'s lane.
/// Only the tests call it, through this library's src path.
@visibleForTesting
Future<void> encryptedBackendQueued(Object backend, String key, int count) {
  final target = backend as EncryptedBackend;
  return keyQueueWhenWaiting(target._queue, key, count);
}

/// Clears the inner store and writes the encryption layer's mark back with the
/// facts it read, so the store keeps its birth format and its unknown fields.
final class _EncryptedClearer implements StoreClearer {
  _EncryptedClearer(this._backend, this._inner);

  final EncryptedBackend _backend;
  final StoreClearer _inner;

  @override
  Future<void> clear() async {
    await _backend._opening.refuseWrite('');
    await _backend._opening.oweAsStored('');
    await _inner.clear();
    await _backend._opening.ensureMark('');
  }
}

/// The mover [EncryptedBackend] offers over an inner backend that has one.
final class _EncryptedMover implements AgeKeepingMover {
  _EncryptedMover(this._backend, this._inner);

  final EncryptedBackend _backend;
  final ObjectMover _inner;

  @override
  bool get keepsTimeOfSealed => _inner is MetadataRewritingMover;

  @override
  Future<void> move(String sourceKey, String destKey) =>
      moveKeepingAge(sourceKey, destKey, (source) => source.agedFrom);

  @override
  Future<void> moveKeepingAge(
    String sourceKey,
    String destKey,
    DateTime? Function(ObjectInfo source) ageToKeep,
  ) => _backend._writes.moveObject(sourceKey, destKey, _inner, ageToKeep);
}

/// The materializer [EncryptedBackend] offers when its decrypted files go into
/// the folder of the inner store.
final class _FolderMaterializer extends _EncryptedMaterializer
    implements StoreFolderMaterializer {
  _FolderMaterializer(super._backend);
}

/// The materializer [EncryptedBackend] offers over an inner backend that has
/// one.
class _EncryptedMaterializer implements ObjectMaterializer {
  _EncryptedMaterializer(this._backend);

  final EncryptedBackend _backend;

  @override
  Future<MaterializedObject> materialize(
    String key, {
    bool decrypt = true,
    bool privateCopy = false,
  }) => _backend._files.materialize(
    key,
    decrypt: decrypt,
    privateCopy: privateCopy,
  );

  /// A handle of [stream] from the plaintext store, or from the inner backend
  /// when there is none: the bytes are the caller's, and this layer stores
  /// nothing under [key].
  @override
  Future<MaterializedObject> materializeStream(
    Stream<List<int>> stream, {
    required String key,
  }) => _backend._files.materializeStream(stream, key: key);
}
