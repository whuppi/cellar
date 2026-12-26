import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/src/contract/backend_capabilities.dart';
import 'package:cellar/src/contract/capabilities/durable_point.dart';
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
import 'package:cellar/src/decorators/encrypted/encryption_key_resolver.dart';
import 'package:cellar/src/decorators/encrypted/object_encryptor.dart';
import 'package:cellar/src/decorators/encrypted/store/encrypted_opening.dart';
import 'package:cellar/src/decorators/encrypted/store/encrypted_reads.dart';
import 'package:cellar/src/decorators/encrypted/store/encrypted_writes.dart';
import 'package:cellar/src/decorators/encrypted/store/seen_info.dart';
import 'package:cellar/src/decorators/encrypted/store/shared_plaintext.dart';
import 'package:cellar/src/decorators/encrypted/store/stream_cipher.dart';
import 'package:cellar/src/foundation/key_queue.dart';
import 'package:cellar/src/rules/key_validation.dart' show isStateKey;
import 'package:meta/meta.dart';

/// Transparent encryption decorator for [StorageBackend].
///
/// Wraps any backend. Per-write encryption decisions come from
/// [WriteOptions]:
/// - `encrypt: true` → encrypt (fails if no key resolves)
/// - `encrypt: false` → plaintext passthrough
/// - `encrypt: null` → fall back to [encryptByDefault]
///
/// The decorator never inspects the key string to decide encryption —
/// the caller is in charge.
///
/// ## Read behavior
///
/// The metadata stored with an object says whether it is encrypted, and the body
/// of an encrypted object must begin with the encryption header. A read needs no
/// [WriteOptions].
///
/// ## Streaming
///
/// `writeStream` and `readStream` hold about one chunk in memory at a time,
/// whatever the size of the object. `write` and `read` hold the whole object.
///
/// ## Operations on one key at the same time
///
/// Every change of one key runs inside a queue for the key: `write`,
/// `replaceMetadata`, `delete`, `copy` and `move`. A streamed write holds no
/// key while its stream runs: it commits once, when the stream ends, and the
/// last commit wins. `deletePrefix` takes no queue: a write that it crosses
/// ends as the inner backend's own write does.
///
/// The store is born 2 only when a complete walk finds nothing but cellar's own
/// state records, and born 1 otherwise. A clear or a delete of everything writes
/// the mark again before it returns, and throws when it cannot; the layer then
/// writes it before its next change.
///
/// Open case, on purpose: a `read` whose record says encrypted, replaced between
/// its head and its body by a plain object whose bytes are themselves a valid
/// ciphertext, returns that ciphertext decrypted, once. The bytes and the
/// record agree, so nothing detects it; a reader that answers the etag it read
/// would close it, and the contract cannot yet say so.
///
/// A read sees one object. `read` and `readStream` take the object's record and
/// the first bytes of its body, and the two must agree on whether it is
/// encrypted. When they do not, the read takes a second head: a changed etag
/// starts the read over, at most four attempts, then fails with a [ReadError].
/// An unchanged object that is plain is read as it is, and a record that says
/// encrypted over bytes with no header throws [CorruptedObjectError].
/// `readRange` needs several inner calls, so it compares the inner head before
/// and after and starts over when the object changed under it, at most four
/// attempts; then it fails with a [ReadError].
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
// 1. The plaintext size of a streamed object is not known until the stream
//    ends, but it follows exactly from the stored length once the chunk size
//    is known, and the chunk size is final when the encryptor emits its
//    header. writeStream therefore takes the header off the encrypted stream
//    before the inner write starts and stores the chunk size it carries
//    (metaEncryptionChunkSize) in the one commit. The file header gets a
//    provisional originalSize=0. head and list take the size from
//    originalSize (a buffered write), else from the chunk size and the stored
//    length, else from the header; readStream and read need
//    none of them, since the end of the stream says which chunk is the last.
//
// 2. The object's record decides whether it is encrypted, and the magic
//    header bytes confirm it. Bytes alone cannot decide: a caller's plain
//    object may begin like a ciphertext. So a ciphertext copied into another
//    backend is read as encrypted only when its metadata is copied with it.
//
// 3. copy() re-encrypts an encrypted object whenever its source and
//    destination keys both resolve, even when they are the same key: the copy
//    then takes a new time and a new etag. A raw byte copy is made only for an
//    object that is not encrypted: when a key does not resolve, nothing says
//    whether the destination could be decrypted, and the copy is refused.
final class EncryptedBackend
    with DisposeGuard
    implements StorageBackend, ObjectMaterializer, StoredEntries {
  /// Wrap `inner` with transparent encryption via `encryptor`, resolving
  /// per-object keys through `keyResolver` (or explicit per-write keys).
  ///
  /// `materialize` decrypts an object into a file that [plaintextMaterializer]
  /// makes. Give one that no backup takes: a `FileSystemBackend` in a cache
  /// folder, with `excludeFromBackup: true`. Without one, `inner` makes the file,
  /// in the bucket's own folder. After a crash the file stays until the store it
  /// is in is opened again.
  ///
  /// Throws [ArgumentError] for a [plaintextMaterializer] whose
  /// `capabilities.materializer` is null: a decrypted handle is made by the
  /// store, so the store must be able to hand one out. Throws one as well for an
  /// `encryptor` whose `headerSize` or `chunkMacSize` is not above 0.
  EncryptedBackend({
    required this._inner,
    required this._encryptor,
    this._keyResolver,
    StorageBackend? plaintextMaterializer,
    this.encryptByDefault = true,
  }) : _plaintextStore = plaintextMaterializer,
       _plaintextMaterializer = _materializerOfPlaintextStore(
         plaintextMaterializer,
       ) {
    for (final (name, size) in [
      ('headerSize', _encryptor.headerSize),
      ('chunkMacSize', _encryptor.chunkMacSize),
    ]) {
      if (size < 1) {
        throw ArgumentError.value(size, 'encryptor.$name', 'must be above 0');
      }
    }
    // Every commit of this layer is the inner store's.
    final point = durablePointOf(_inner);
    if (point != null) offerDurablePoint(this, point);
  }

  late final EncryptedOpening _opening = EncryptedOpening(
    inner: _inner,
    plaintextStore: _plaintextStore,
    checkNotDisposed: checkNotDisposed,
  );
  late final StreamCipher _cipher = StreamCipher(
    seen: _seen,
    encryptor: _encryptor,
    inner: _inner,
    keyResolver: _keyResolver,
  );
  late final SeenInfo _seen = SeenInfo(
    inner: _inner,
    encryptor: _encryptor,
    storeBorn: () => _opening.storeBorn,
  );
  late final EncryptedReads _reads = EncryptedReads(
    cipher: _cipher,
    opening: _opening,
    seen: _seen,
    checkNotDisposed: checkNotDisposed,
    inner: _inner,
    encryptor: _encryptor,
    keyResolver: _keyResolver,
  );
  late final EncryptedWrites _writes = EncryptedWrites(
    cipher: _cipher,
    opening: _opening,
    reads: _reads,
    seen: _seen,
    checkNotDisposed: checkNotDisposed,
    encryptByDefault: encryptByDefault,
    queue: _queue,
    inner: _inner,
    encryptor: _encryptor,
    keyResolver: _keyResolver,
  );
  late final PlaintextFiles _files = PlaintextFiles(
    opening: _opening,
    reads: _reads,
    seen: _seen,
    checkNotDisposed: checkNotDisposed,
    inner: _inner,
    plaintextMaterializer: _plaintextMaterializer,
    keyResolver: _keyResolver,
  );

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
        'plaintextMaterializer',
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
    // An encryption layer is not a chunk store. The ciphertext is not bound to
    // the storage key, so an object whose key is the same on both sides moves
    // as it is; see [EncryptedWrites.moveObject].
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
    materializer: _inner.capabilities.materializer == null ? null : this,
    // The bytes live where the inner backend puts them.
    persistence: _inner.capabilities.persistence,
    // The leftovers are the inner backend's.
    leftovers: _inner.capabilities.leftovers,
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
  final ObjectEncryptor _encryptor;
  final EncryptionKeyResolver? _keyResolver;

  /// The plaintext store's materializer, null without a plaintext store.
  final ObjectMaterializer? _plaintextMaterializer;

  /// Default encryption policy when [WriteOptions.encrypt] is null.
  final bool encryptByDefault;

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
  /// key meanwhile. When the first bytes and the object's record disagree on
  /// whether it is encrypted, the read may start over, always before the
  /// listener gets a byte.
  @override
  Stream<List<int>> readStream(String key) => _reads.readStream(key);

  /// A read of a range takes several calls of the inner backend, so it is
  /// checked: the inner head before and after must have the same etag (the same
  /// size and modification time on a backend with no etags), or the whole read
  /// starts over. After four attempts the read fails with a
  /// [ReadError]. A failure that comes with equal heads (a damaged chunk, a
  /// header that does not parse) is rethrown when a second attempt fails the
  /// same way; with different heads it is the object changing, and is retried.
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

  @override
  Future<MaterializedObject> materialize(
    String key, {
    bool decrypt = true,
    bool privateCopy = false,
  }) => _files.materialize(key, decrypt: decrypt, privateCopy: privateCopy);

  /// A handle of [stream] from the plaintext store, or from the inner backend
  /// when there is none: the bytes are the caller's, and this layer stores
  /// nothing under [key].
  @override
  Future<MaterializedObject> materializeStream(
    Stream<List<int>> stream, {
    required String key,
  }) => _files.materializeStream(stream, key: key);

  // ── Lifecycle ──

  @override
  String get disposeLabel => 'EncryptedBackend';

  @override
  Future<void> dispose() async {
    // Ownership rule: inner and plaintextMaterializer are caller-provided, so
    // their creators dispose them — this layer only arms its own guard.
    markDisposed();
    _files.shared.clear();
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
  Future<void> move(String sourceKey, String destKey) =>
      moveKeepingAge(sourceKey, destKey, (source) => source.agedFrom);

  @override
  Future<void> moveKeepingAge(
    String sourceKey,
    String destKey,
    DateTime? Function(ObjectInfo source) ageToKeep,
  ) => _backend._writes.moveObject(sourceKey, destKey, _inner, ageToKeep);
}
