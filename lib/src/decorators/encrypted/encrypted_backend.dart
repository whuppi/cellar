import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/src/contract/backend_capabilities.dart';
import 'package:cellar/src/contract/capabilities/object_materializer.dart';
import 'package:cellar/src/contract/capabilities/object_mover.dart';
import 'package:cellar/src/contract/capabilities/store_clearer.dart';
import 'package:cellar/src/contract/capabilities/stored_bytes.dart';
import 'package:cellar/src/contract/dispose_guard.dart';
import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/contract/list_page.dart';
import 'package:cellar/src/contract/materialized_object.dart';
import 'package:cellar/src/contract/object_info.dart';
import 'package:cellar/src/contract/storage_backend.dart';
import 'package:cellar/src/contract/write_options.dart';
import 'package:cellar/src/decorators/encrypted/encrypted_geometry.dart';
import 'package:cellar/src/decorators/encrypted/encryption_key_resolver.dart';
import 'package:cellar/src/decorators/encrypted/format/encrypted_ladder.dart'
    show isDecryptedTempKey, runEncryptedOpening;
import 'package:cellar/src/decorators/encrypted/object_encryptor.dart';
import 'package:cellar/src/format/record_check.dart'
    show buildRecord, decodeRecord;
import 'package:cellar/src/format/specs/encryption/format_2_0.dart'
    show encryptedObjectMetadata2_0;
import 'package:cellar/src/foundation/key_queue.dart';
import 'package:cellar/src/rules/key_validation.dart'
    show encryptedStateKey, isStateKey;
import 'package:cellar/src/rules/metadata_validation.dart';
import 'package:cellar/src/rules/reserved_metadata.dart';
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
/// Reads auto-detect encrypted bytes by checking the magic header. No
/// WriteOptions needed at read time; the file format is self-describing.
///
/// ## Streaming
///
/// Write and read paths are truly streaming. Memory is O(chunkSize),
/// not O(the object's size). Safe for arbitrarily large objects.
///
/// ## Operations on one key at the same time
///
/// Every change of one key runs inside a queue for the key: `write`,
/// `writeStream` (the encrypted one is one call of the inner backend),
/// `replaceMetadata`, `delete`, `copy` and `move`. A streamed write therefore
/// holds its key until its stream ends, and every other change of the key
/// waits for it. `deletePrefix` takes no queue, since it would wait for a
/// stream: a streamed write that a prefix delete crosses ends as the inner
/// backend's own streamed write does (over the chunk layer, with a
/// [WriteError]).
///
/// A read sees one object. `read` and `readStream` consume one read of the
/// inner object, cut it into chunks and decide from its first bytes whether
/// it is encrypted. `readRange` needs several inner calls, so it compares
/// the inner head before and after and starts over, at most four times, when
/// the object changed under it; then it fails with a [ReadError].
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
//    length, else (head only) from the header; readStream and read need
//    none of them, since the end of the stream says which chunk is the last.
//
// 2. Reads auto-detect encryption via magic header bytes, not via
//    metadata. So a file encrypted on one backend is readable on any
//    other backend that returns the same bytes — no external state
//    needed to decide "is this encrypted." The metadata is
//    supplementary (carries the size facts); it is not authoritative for
//    the encrypted/plaintext decision.
//
// 3. copy() re-encrypts when source and destination resolve to
//    different encryption keys (cross-tenant copies, key rotation).
//    Same-key copies fall through to a raw byte copy.
class EncryptedBackend
    with DisposeGuard
    implements StorageBackend, ObjectMaterializer {
  /// Wrap `inner` with transparent encryption via `encryptor`, resolving
  /// per-object keys through `keyResolver` (or explicit per-write keys).
  ///
  /// Throws [ArgumentError] for a [plaintextMaterializer] whose
  /// `capabilities.materializer` is null: a decrypted handle is made by the
  /// store, so the store must be able to hand one out.
  EncryptedBackend({
    required this._inner,
    required this._encryptor,
    this._keyResolver,
    StorageBackend? plaintextMaterializer,
    this.encryptByDefault = true,
  }) : _plaintextStore = plaintextMaterializer,
       _plaintextMaterializer = _materializerOfPlaintextStore(
         plaintextMaterializer,
       );

  /// The store the layer decrypts handles into, or null without one.
  final StorageBackend? _plaintextStore;

  /// The layer's opening step finished, run or running. Package-internal: the
  /// facade waits for it at open.
  @internal
  Future<void> get openingDone => _openingStep();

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
    // An encryption layer is not a chunk store.
    // The ciphertext is not bound to the storage key, so an object whose key
    // is the same on both sides moves as it is; see [_move].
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

  /// The decrypted handles this instance shares, by object key and etag: one
  /// per version that a caller holds. Its decrypt is this instance's alone.
  final Map<(String, String), _SharedPlaintext> _shared = {};

  /// How often a shared materialize refills after the object changed under it.
  static const int _fillRounds = 3;

  /// The opening step's rung runs once per instance.
  Future<void>? _opening;

  /// Whether old temp keys are hidden from this instance's listings: true
  /// while the opening rung could not remove every leftover.
  bool _hidesOldTemps = false;

  /// The one-time opening step, awaited by every operation. A failure clears
  /// the step so the next operation tries again.
  Future<void> _openingStep() => _opening ??= _runOpening();

  Future<void> _runOpening() async {
    try {
      _hidesOldTemps = !await runEncryptedOpening(
        inner: _inner,
        plaintext: _plaintextStore,
      );
    } catch (error, stack) {
      _opening = null;
      Error.throwWithStackTrace(error, stack);
    }
  }

  bool _hides(String key) =>
      isStateKey(key) || (_hidesOldTemps && isDecryptedTempKey(key));

  /// The plaintext store's materializer, null without a plaintext store.
  final ObjectMaterializer? _plaintextMaterializer;

  /// Default encryption policy when [WriteOptions.encrypt] is null.
  final bool encryptByDefault;

  // ── Write ──

  void _refuseTempKey(String key) {
    if (isDecryptedTempKey(key)) {
      throw InvalidKeyError(
        key,
        'This key shape belongs to the decrypted temp layout',
      );
    }
  }

  @override
  Future<void> write(
    String key,
    Uint8List bytes, [
    WriteOptions options = const WriteOptions(),
  ]) async {
    checkNotDisposed();
    _refuseTempKey(key);
    await _openingStep();
    _refuseOwnNames(key, options.metadata);
    final shouldEncrypt = options.encrypt ?? encryptByDefault;

    // Every change of a key waits for the one that holds it, so a write
    // never lands while a streamed write of the key fills.
    if (!shouldEncrypt) {
      return _queue.run(key, () => _inner.write(key, bytes, options));
    }

    final encKey = await _resolveKey(key, options);
    final encrypted = await _encryptor.encryptBytes(bytes, encKey);

    final encOptions = WriteOptions(
      contentType: options.contentType,
      metadata: {
        ...options.metadata,
        ..._ownNames({
          metaEncrypted: 'true',
          metaOriginalSize: bytes.length.toString(),
        }),
      },
      ifAbsent: options.ifAbsent,
      ifMatch: options.ifMatch,
      agedFrom: options.agedFrom,
    );
    return _queue.run(key, () => _inner.write(key, encrypted, encOptions));
  }

  @override
  Future<void> writeStream(
    String key,
    Stream<List<int>> byteStream, [
    WriteOptions options = const WriteOptions(),
  ]) async {
    checkNotDisposed();
    _refuseTempKey(key);
    await _openingStep();
    _refuseOwnNames(key, options.metadata);
    final shouldEncrypt = options.encrypt ?? encryptByDefault;

    // The key is held until the caller's stream ends, so no other change of
    // the key lands while the stream fills.
    if (!shouldEncrypt) {
      return _queue.run(
        key,
        () => _inner.writeStream(key, byteStream, options),
      );
    }
    return _queue.run(
      key,
      () => _writeEncryptedStream(key, byteStream, options),
    );
  }

  /// The encrypted streamed write of [key]; the caller holds [key].
  Future<void> _writeEncryptedStream(
    String key,
    Stream<List<int>> byteStream,
    WriteOptions options,
  ) async {
    final encKey = await _resolveKey(key, options);

    // True streaming encrypt — per-chunk MACs, never buffers whole file.
    // Progress is reported here, in plaintext space — the inner backend
    // only sees ciphertext counts (header + MAC overhead), which would
    // skew a progress bar sized to the source.
    var plainBytes = 0;
    final countingStream = byteStream.map((chunk) {
      plainBytes += chunk.length;
      options.onProgress?.call(plainBytes, null);
      return chunk;
    });

    final encrypted = StreamIterator<List<int>>(
      _encryptor.encryptStream(
        countingStream,
        encKey,
        chunkSize: ObjectEncryptor.defaultChunkSize,
      ),
    );
    try {
      // The plaintext size is not known until the stream ends, but it
      // follows from the stored length and the chunk size, which is final
      // when the header is emitted. Taking the header first puts that chunk
      // size into the metadata of the one commit. It is the header's, not
      // the size asked for: an encryptor may choose its own.
      final first = await _takeHeader(key, encrypted);
      final int chunkSize;
      try {
        chunkSize = _encryptor
            .parseHeader(Uint8List.sublistView(first, 0, _encryptor.headerSize))
            .chunkSize;
      } on Object catch (error, stack) {
        // A header the encryptor itself refuses fails the write, which no
        // object comes from; the finally below cancels the stream.
        Error.throwWithStackTrace(WriteError(key, cause: error), stack);
      }
      // onProgress is deliberately absent: the counting stream above
      // already reports it in plaintext space.
      await _inner.writeStream(
        key,
        _replayed(first, encrypted),
        WriteOptions(
          contentType: options.contentType,
          metadata: {
            ...options.metadata,
            ..._ownNames({
              metaEncrypted: 'true',
              if (chunkSize > 0) metaEncryptionChunkSize: chunkSize.toString(),
            }),
          },
          ifAbsent: options.ifAbsent,
          ifMatch: options.ifMatch,
          agedFrom: options.agedFrom,
        ),
      );
    } finally {
      // However the inner write ended, the encrypted stream, and through it
      // the caller's, is not left open.
      await encrypted.cancel();
    }
  }

  /// The bytes of [encrypted] up to and including its header, which may come
  /// in any number of events and together with data.
  Future<Uint8List> _takeHeader(
    String key,
    StreamIterator<List<int>> encrypted,
  ) async {
    var taken = Uint8List(0);
    while (taken.length < _encryptor.headerSize) {
      if (!await encrypted.moveNext()) {
        throw WriteError(
          key,
          cause: "the encryptor's stream ended before its header",
        );
      }
      taken = _joined(taken, encrypted.current);
    }
    return taken;
  }

  /// [first], then the rest of [rest]; [rest] is cancelled when the listener
  /// stops.
  Stream<List<int>> _replayed(
    Uint8List first,
    StreamIterator<List<int>> rest,
  ) async* {
    try {
      yield first;
      while (await rest.moveNext()) {
        yield rest.current;
      }
    } finally {
      await rest.cancel();
    }
  }

  // ── Read ──

  @override
  Future<Uint8List> read(String key) async {
    checkNotDisposed();
    await _openingStep();
    final raw = await _inner.read(key);
    if (!_encryptor.isEncrypted(raw)) return raw;

    final encKey = await _keyResolver?.resolveKey(key);
    // The object is encrypted but no key resolved. Returning the ciphertext
    // here would hand a caller raw encrypted bytes as if they were plaintext —
    // a silent data-integrity hole. Fail loudly instead.
    if (encKey == null) throw EncryptionKeyMissingError(key);

    // A streaming write leaves a provisional header (originalSize == 0); the
    // true size is not in the header. decryptBytes trusts only the header, so
    // for provisional headers cut the bytes already read into chunks the way
    // [readStream] does, without a second read of the inner object.
    if (_encryptor.parseHeader(raw).originalSize > 0) {
      return _encryptor.decryptBytes(raw, encKey);
    }
    final builder = BytesBuilder(copy: false);
    await for (final chunk in _decrypting(key, Stream.value(raw))) {
      builder.add(chunk);
    }
    return builder.takeBytes();
  }

  /// One read of the inner object, from its first byte to its last: the
  /// object stays the one it started on, whatever happens to the key
  /// meanwhile. Whether the bytes are encrypted is read from the bytes.
  @override
  Stream<List<int>> readStream(String key) {
    return _readStreamWhenReady(key, _openingForStream());
  }

  /// Starts the opening step before a stream-returning operation returns. A
  /// disposed backend answers null, and the stream reports the error when it
  /// is listened to.
  Future<void>? _openingForStream() {
    try {
      checkNotDisposed();
      return _openingStep();
    } catch (_) {
      return null;
    }
  }

  Stream<List<int>> _readStreamWhenReady(
    String key,
    Future<void>? ready,
  ) async* {
    checkNotDisposed();
    if (ready != null) await ready;
    yield* _decrypting(key, _inner.readStream(key));
  }

  /// Decrypts the inner object's [source], which is read once.
  ///
  /// The first [ObjectEncryptor.headerSize] bytes say what the object is: an
  /// object that does not start with the encryption header, or that ends
  /// before it, is plaintext and passes through as it comes. Otherwise the
  /// rest is cut into pieces of one chunk and its MAC, with one piece of
  /// look-ahead: a piece is the final chunk when the stream ends after it.
  /// An object with no bytes after its header yields nothing.
  Stream<List<int>> _decrypting(String key, Stream<List<int>> source) async* {
    final iterator = StreamIterator<List<int>>(source);
    try {
      var buffer = Uint8List(0);
      var ended = false;
      Future<void> more() async {
        if (await iterator.moveNext()) {
          buffer = _joined(buffer, iterator.current);
        } else {
          ended = true;
        }
      }

      final headerSize = _encryptor.headerSize;
      while (buffer.length < headerSize && !ended) {
        await more();
      }
      if (buffer.length < headerSize || !_encryptor.isEncrypted(buffer)) {
        if (buffer.isNotEmpty) yield buffer;
        while (!ended && await iterator.moveNext()) {
          yield iterator.current;
        }
        return;
      }

      final encKey = await _keyResolver?.resolveKey(key);
      if (encKey == null) throw EncryptionKeyMissingError(key);
      final header = _encryptor.parseHeader(
        Uint8List.sublistView(buffer, 0, headerSize),
      );
      if (header.chunkSize <= 0) {
        throw InvalidHeaderError(key, cause: 'the chunk size is zero');
      }
      final unit = header.chunkSize + _encryptor.chunkMacSize;
      buffer = Uint8List.sublistView(buffer, headerSize);
      for (var index = 0; ; index++) {
        while (buffer.length <= unit && !ended) {
          await more();
        }
        if (buffer.isEmpty) return;
        final isFinal = buffer.length <= unit;
        final piece = Uint8List.sublistView(
          buffer,
          0,
          isFinal ? buffer.length : unit,
        );
        buffer = Uint8List.sublistView(buffer, piece.length);
        final plain = await _encryptor.decryptChunk(
          piece,
          encKey,
          header.nonce,
          index,
          isFinalChunk: isFinal,
        );
        if (plain.isNotEmpty) yield plain;
        if (isFinal) return;
      }
    } finally {
      await iterator.cancel();
    }
  }

  Uint8List _joined(Uint8List head, List<int> next) {
    final bytes = next is Uint8List ? next : Uint8List.fromList(next);
    if (head.isEmpty) return bytes;
    return (BytesBuilder(copy: false)
          ..add(head)
          ..add(bytes))
        .takeBytes();
  }

  /// How many times [readRange] starts over when the object changes under it.
  static const int _rangeAttempts = 4;

  /// A read of a range takes several calls of the inner backend, so it is
  /// checked: the inner head before and after must agree in size and
  /// modification time, or the whole read starts over. After
  /// [_rangeAttempts] attempts the read fails with a [ReadError]. A failure
  /// that comes with equal heads (a damaged chunk, a header that does not
  /// parse) is rethrown when a second attempt fails the same way; with
  /// different heads it is the object changing, and is retried.
  @override
  Future<Uint8List> readRange(
    String key, {
    required int start,
    required int length,
  }) async {
    checkNotDisposed();
    await _openingStep();
    Object? earlier;
    for (var attempt = 0; attempt < _rangeAttempts; attempt++) {
      final before = await _inner.head(key);
      if (before == null) throw ObjectNotFoundError(key);
      Uint8List? result;
      Object? failure;
      StackTrace? failureStack;
      try {
        result = await _readRangeOnce(key, before, start, length);
      } on Object catch (error, stack) {
        if (!_mayBeAChange(error)) Error.throwWithStackTrace(error, stack);
        failure = error;
        failureStack = stack;
      }
      final after = await _inner.head(key);
      // The identity of a version is its etag. A time and a size only stand in
      // for it on a backend that keeps no etags.
      final unchanged =
          after != null &&
          (before.etag != null && after.etag != null
              ? after.etag == before.etag
              : after.size == before.size &&
                    after.lastModified == before.lastModified);
      if (failure == null) {
        if (unchanged) return result!;
        continue;
      }
      if (!unchanged) continue;
      if (earlier != null && earlier.runtimeType == failure.runtimeType) {
        Error.throwWithStackTrace(failure, failureStack!);
      }
      earlier = failure;
    }
    throw ReadError(key, cause: 'the object kept changing while it was read');
  }

  /// Whether [error], thrown while a range was read, may come from the object
  /// changing between the calls the read made.
  bool _mayBeAChange(Object error) {
    if (error is StorageError) {
      return error is ChunkVerificationError ||
          error is CorruptedObjectError ||
          error is InvalidHeaderError ||
          error is ObjectNotFoundError;
    }
    return error is _ShortRange ||
        error is RangeError ||
        error is ArgumentError;
  }

  /// One attempt of [readRange], on the object [info] describes.
  Future<Uint8List> _readRangeOnce(
    String key,
    ObjectInfo info,
    int start,
    int length,
  ) async {
    if (info.metadata[metaEncrypted] != 'true') {
      final plain = await _inner.readRange(key, start: start, length: length);
      final expected = _rangeLength(info.size, start, length);
      if (plain.length < expected) throw const _ShortRange();
      return plain;
    }

    final encKey = await _keyResolver?.resolveKey(key);
    if (encKey == null) throw EncryptionKeyMissingError(key);

    final g = await _resolveGeometry(key, info);

    // Chunk-aware range read — only decrypt overlapping chunks
    final firstChunk = start ~/ g.chunkSize;
    final lastChunk = (start + length - 1) ~/ g.chunkSize;

    final buffer = BytesBuilder(copy: false);
    for (var i = firstChunk; i <= lastChunk && i < g.chunkCount; i++) {
      final isLastChunk = i == g.chunkCount - 1;
      final dataSize = isLastChunk
          ? g.originalSize - (i * g.chunkSize)
          : g.chunkSize;
      final chunkTotalSize = dataSize + _encryptor.chunkMacSize;
      final chunkStart =
          g.headerSize + (i * (g.chunkSize + _encryptor.chunkMacSize));

      final chunkData = await _inner.readRange(
        key,
        start: chunkStart,
        length: chunkTotalSize,
      );

      final decrypted = await _encryptor.decryptChunk(
        chunkData,
        encKey,
        g.nonce,
        i,
        isFinalChunk: isLastChunk,
      );
      buffer.add(decrypted);
    }

    // Slice to the exact requested range. Clamp the end so an over-length
    // request returns the available bytes instead of throwing — matching the
    // clamping every other backend does.
    final chunkAlignedStart = firstChunk * g.chunkSize;
    final offsetInFirstChunk = start - chunkAlignedStart;
    final fullDecrypted = buffer.takeBytes();
    final end = (offsetInFirstChunk + length).clamp(0, fullDecrypted.length);

    final slice = Uint8List.sublistView(fullDecrypted, offsetInFirstChunk, end);
    if (slice.length < _rangeLength(g.originalSize, start, length)) {
      throw const _ShortRange();
    }
    return slice;
  }

  /// How many bytes a range of an object of [size] bytes holds.
  int _rangeLength(int size, int start, int length) {
    final end = start + length < size ? start + length : size;
    return end > start ? end - start : 0;
  }

  // ── Metadata ──

  @override
  Future<ObjectInfo?> head(String key) async {
    checkNotDisposed();
    await _openingStep();
    for (var attempt = 0; attempt < _rangeAttempts; attempt++) {
      final before = await _inner.head(key);
      if (before == null) return null;
      if (!_needsHeader(before)) return _asSeenInfo(before);
      final seen = await _seenInfoOf(before);
      if (seen != null) return seen;
    }
    throw ReadError(key, cause: 'the object kept changing while it was read');
  }

  /// Whether the plaintext size of [info] comes from a header read: an
  /// encrypted object whose metadata names no size.
  bool _needsHeader(ObjectInfo info) =>
      info.metadata[metaEncrypted] == 'true' &&
      _namedSize(info, strict: true) == null;

  /// The information of the version [listed] describes, its plaintext size read
  /// from the header. Both inner heads must name that version around the read,
  /// so the size is of that version; null when the key holds another one.
  Future<ObjectInfo?> _seenInfoOf(ObjectInfo listed) async {
    final before = await _inner.head(listed.key);
    if (before == null || before.etag != listed.etag) return null;
    final geometry = await _resolveGeometry(listed.key, before);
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
  Future<ObjectInfo> _asSeenInfo(ObjectInfo info) async {
    if (info.metadata[metaEncrypted] != 'true') {
      return info.copyWith(metadata: _withoutLaterNames(info.metadata));
    }
    final named = _namedSize(info, strict: true);
    if (named != null) return _asSeen(info, size: named);
    final g = await _resolveGeometry(info.key, info);
    return _asSeen(info, size: g.originalSize);
  }

  /// The plaintext size the metadata of the encrypted object [info] names,
  /// with no byte read: [metaOriginalSize] when present, else the size that
  /// follows from [metaEncryptionChunkSize] and the stored length. Null when
  /// it names neither. A chunk size over a stored length shorter than its own
  /// framing throws [CorruptedObjectError] when [strict], and names nothing
  /// otherwise.
  int? _namedSize(ObjectInfo info, {required bool strict}) {
    final named = namedEncryptedGeometrySize(
      metadata: info.metadata,
      storedSize: info.size,
      headerSize: _encryptor.headerSize,
      macSize: _encryptor.chunkMacSize,
    );
    if (named.originalSize != null) return named.originalSize;
    if (!named.invalidFraming || !strict) return null;
    throw CorruptedObjectError(
      info.key,
      cause: 'ciphertext shorter than its own framing',
    );
  }

  /// [info] as a caller sees it: an encrypted object's metadata holds only
  /// what the caller wrote, since [encryptedMetadataNames] are this layer's
  /// own and a later build's names are left out, and [ObjectInfo.encrypted]
  /// says what they said. [size] replaces the stored (ciphertext) size.
  ObjectInfo _asSeen(ObjectInfo info, {required int size}) => info.copyWith(
    size: size,
    metadata: {
      for (final entry in _withoutLaterNames(info.metadata).entries)
        if (!encryptedMetadataNames.contains(entry.key)) entry.key: entry.value,
    },
    encrypted: true,
  );

  /// [metadata] without the names a later build keeps (see
  /// [isLaterCellarName]). A name this build knows stays: the layer above
  /// reads its own facts under it.
  Map<String, String> _withoutLaterNames(Map<String, String> metadata) => {
    for (final entry in metadata.entries)
      if (!isLaterCellarName(entry.key)) entry.key: entry.value,
  };

  /// [metadata] without the names this layer keeps and the names cellar keeps
  /// (see [isCellarName]): what a new copy of its bytes starts with.
  Map<String, String> _withoutOwnNames(Map<String, String> metadata) => {
    for (final entry in metadata.entries)
      if (!encryptedMetadataNames.contains(entry.key) &&
          !isCellarName(entry.key))
        entry.key: entry.value,
  };

  /// Refuses a name this layer keeps in the record: the record is written
  /// from the caller's map plus these names, so a caller's value could only
  /// replace the layer's own, and a plaintext object marked encrypted could
  /// not be read.
  void _refuseOwnNames(String key, Map<String, String> metadata) =>
      refuseOwnMetadataNames(
        metadata,
        encryptedMetadataNames,
        key: key,
        layer: 'EncryptedBackend',
      );

  @override
  Future<bool> exists(String key) async {
    checkNotDisposed();
    await _openingStep();
    return _inner.exists(key);
  }

  // ── Delete ──

  @override
  Future<void> delete(String key, {String? ifMatch}) async {
    checkNotDisposed();
    await _openingStep();
    return _queue.run(key, () => _inner.delete(key, ifMatch: ifMatch));
  }

  @override
  Future<void> deletePrefix(String prefix) async {
    checkNotDisposed();
    await _openingStep();
    return _inner.deletePrefix(prefix);
  }

  // ── List ──

  /// A page of the inner backend's. An entry's
  /// [ObjectEntry.storedBytes] is what the inner backend stores, ciphertext
  /// included. With [withInfo], each entry's information is the inner one made
  /// as [head] makes it: the plaintext size, this layer's own metadata names
  /// removed, `encrypted` true. An object whose information cannot be read
  /// keeps its entry with a null info.
  @override
  Stream<ObjectEntry> walk(String prefix, {bool withInfo = false}) {
    return _walkWhenReady(
      prefix,
      withInfo: withInfo,
      ready: _openingForStream(),
    );
  }

  Stream<ObjectEntry> _walkWhenReady(
    String prefix, {
    required bool withInfo,
    required Future<void>? ready,
  }) async* {
    checkNotDisposed();
    if (ready != null) await ready;
    yield* _inner
        .walk(prefix, withInfo: withInfo)
        .where((entry) => !_hides(entry.key))
        .asyncExpand((entry) async* {
          final listed = withInfo ? await _listedEntry(entry) : entry;
          if (listed != null) yield listed;
        });
  }

  @override
  Future<ListPage> listPage(
    String prefix, {
    String? cursor,
    required int limit,
    bool withInfo = false,
  }) async {
    checkNotDisposed();
    await _openingStep();
    final page = await _inner.listPage(
      prefix,
      cursor: cursor,
      limit: limit,
      withInfo: withInfo,
    );
    final entries = <ObjectEntry>[];
    for (final entry in page.entries) {
      if (_hides(entry.key)) continue;
      final listed = withInfo ? await _listedEntry(entry) : entry;
      if (listed != null) entries.add(listed);
    }
    return ListPage(entries: entries, cursor: page.cursor);
  }

  /// [entry] with its information, as a listing gives it. The entry describes
  /// the version its information describes: the plaintext size of an object
  /// whose metadata names none comes from a header read pinned to the listed
  /// etag ([_seenInfoOf]). When the key holds another version by then, the
  /// whole entry is rebuilt from [head], and dropped when the key is gone. A
  /// corrupt object is listed with a null info, and `head` names the error.
  Future<ObjectEntry?> _listedEntry(ObjectEntry entry) async {
    final listed = entry.info;
    if (listed == null) return entry;
    try {
      if (!_needsHeader(listed)) {
        return _entryWith(entry, await _asSeenInfo(listed));
      }
      final seen = await _seenInfoOf(listed);
      if (seen != null) return _entryWith(entry, seen);
    } on CorruptedObjectError {
      return _entryWith(entry, null);
    } on ObjectNotFoundError {
      // The object went between the listing and its header read: judged below
      // as a replacement, which head then answers.
    }
    try {
      final now = await head(entry.key);
      if (now == null) return null;
      return ObjectEntry(
        key: entry.key,
        storedBytes: now.storedBytes,
        lastModified: now.lastModified,
        info: now,
      );
    } on CorruptedObjectError {
      return _entryWith(entry, null);
    }
  }

  ObjectEntry _entryWith(ObjectEntry entry, ObjectInfo? info) => ObjectEntry(
    key: entry.key,
    storedBytes: entry.storedBytes,
    lastModified: entry.lastModified,
    info: info,
  );

  // ── Copy ──

  @override
  Future<void> copy(String sourceKey, String destKey) async {
    checkNotDisposed();
    _refuseTempKey(destKey);
    await _openingStep();
    return _queue.run(destKey, () => _copy(sourceKey, destKey));
  }

  /// [copy], for a caller that holds [destKey].
  Future<void> _copy(String sourceKey, String destKey) async {
    final info = await _inner.head(sourceKey);
    if (info == null) throw ObjectNotFoundError(sourceKey);

    if (info.metadata[metaEncrypted] != 'true') {
      // Not encrypted — simple copy
      return _inner.copy(sourceKey, destKey);
    }

    // Encrypted — re-encrypt with the destination key
    // This ensures cross-profile copies work correctly
    final sourceEncKey = await _keyResolver?.resolveKey(sourceKey);
    final destEncKey = await _keyResolver?.resolveKey(destKey);

    if (sourceEncKey == null && destEncKey == null) {
      // Locked copy — neither side resolves (e.g. a locked profile).
      // A byte copy keeps the object intact and still encrypted with its
      // original key: nothing is exposed, nothing is mis-keyed.
      return _inner.copy(sourceKey, destKey);
    }
    if (sourceEncKey == null || destEncKey == null) {
      // Exactly one side resolves. A byte copy here would stamp the
      // destination with ciphertext its own key can't decrypt (MAC
      // failures later, far from the cause); re-keying silently is worse.
      throw EncryptionKeyMissingError(
        sourceEncKey == null ? sourceKey : destKey,
      );
    }

    // Read-decrypt source → write-encrypt dest, carrying the caller's
    // metadata across. writeStream adds this layer's own names for the
    // destination.
    final plainStream = readStream(sourceKey);
    await _writeEncryptedStream(
      destKey,
      plainStream,
      WriteOptions(
        encrypt: true,
        encryptionKey: destEncKey,
        contentType: info.contentType,
        metadata: _withoutOwnNames(info.metadata),
      ),
    );
  }

  // ── Move ──

  /// Moves the object the way [copy] decides to copy it, by the encryption
  /// keys the two keys resolve to: an object that is not encrypted, two
  /// locked keys and the same key on both sides are the inner backend's move
  /// ([inner]), since the ciphertext does not depend on the storage key;
  /// exactly one key throws `EncryptionKeyMissingError`, and two different
  /// keys re-encrypt the object into the destination, then delete the source.
  /// The inner moves keep the time the object was written; the re-encrypting
  /// move writes new bytes, so the destination takes a new time. It is the one
  /// move that does not keep it.
  Future<void> _move(
    String sourceKey,
    String destKey,
    ObjectMover inner,
  ) async {
    checkNotDisposed();
    _refuseTempKey(destKey);
    await _openingStep();
    return _queue.runAll([
      sourceKey,
      destKey,
    ], () => _moveHeld(sourceKey, destKey, inner));
  }

  /// [_move], for a caller that holds both keys.
  Future<void> _moveHeld(
    String sourceKey,
    String destKey,
    ObjectMover inner,
  ) async {
    final info = await _inner.head(sourceKey);
    if (info == null) throw ObjectNotFoundError(sourceKey);
    if (info.metadata[metaEncrypted] != 'true') {
      return inner.move(sourceKey, destKey);
    }
    final sourceEncKey = await _keyResolver?.resolveKey(sourceKey);
    final destEncKey = await _keyResolver?.resolveKey(destKey);
    if (sourceEncKey == null && destEncKey == null) {
      return inner.move(sourceKey, destKey);
    }
    if (sourceEncKey == null || destEncKey == null) {
      throw EncryptionKeyMissingError(
        sourceEncKey == null ? sourceKey : destKey,
      );
    }
    if (identical(sourceEncKey, destEncKey) || sourceEncKey == destEncKey) {
      return inner.move(sourceKey, destKey);
    }
    await _copy(sourceKey, destKey);
    await _inner.delete(sourceKey);
  }

  // ── Metadata update ──

  @override
  Future<void> replaceMetadata(
    String key, {
    String? contentType,
    Map<String, String> metadata = const {},
    String? ifMatch,
  }) async {
    checkNotDisposed();
    await _openingStep();
    _refuseOwnNames(key, metadata);
    // Preserve the internal encryption names. metadata is REPLACED, not
    // merged, so passing only user metadata would strip
    // [encryptedMetadataNames] — leaving readStream, readRange, and head
    // unable to tell the object is encrypted, handing back ciphertext as
    // plaintext. The head and the update are one step of the key's queue.
    // The names cellar keeps that a caller does not see (a later build's) are
    // carried from the stored record too, encrypted or not.
    return _queue.run(key, () async {
      final info = await _inner.head(key);
      final kept = {
        for (final entry
            in (info?.metadata ?? const <String, String>{}).entries)
          if (isLaterCellarName(entry.key)) entry.key: entry.value,
      };
      if (info == null || info.metadata[metaEncrypted] != 'true') {
        return _inner.replaceMetadata(
          key,
          contentType: contentType,
          metadata: {...metadata, ...kept},
          ifMatch: ifMatch,
        );
      }
      return _inner.replaceMetadata(
        key,
        contentType: contentType,
        metadata: {...metadata, ...kept, ..._copiedNames(info.metadata)},
        ifMatch: ifMatch,
      );
    });
  }

  // ── Private helpers ──

  /// The metadata names this layer writes on an encrypted object, built through
  /// the encrypted object metadata spec: a name the spec does not list is refused.
  Map<String, String> _ownNames(Map<String, String> names) => {
    for (final entry in buildRecord(
      encryptedObjectMetadata2_0,
      names,
    ).map.entries)
      entry.key: entry.value! as String,
  };

  /// The three names a replace carries forward from the inner head: decoded
  /// through the spec, which keeps the names it lists, and built again.
  Map<String, String> _copiedNames(Map<String, String> head) => _ownNames({
    for (final entry in decodeRecord(
      encryptedObjectMetadata2_0,
      head,
    ).known.entries)
      entry.key: entry.value! as String,
  });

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
  _resolveGeometry(String key, ObjectInfo info) async {
    final headerBytes = await _inner.readRange(
      key,
      start: 0,
      length: _encryptor.headerSize,
    );
    final header = _encryptor.parseHeader(headerBytes);
    final geometry = resolveEncryptedGeometry(
      headerOriginalSize: header.originalSize,
      headerChunkSize: header.chunkSize,
      headerChunkCount: header.chunkCount,
      headerSize: header.headerSize,
      storedSize: info.size,
      macSize: _encryptor.chunkMacSize,
    );
    if (geometry == null) {
      throw CorruptedObjectError(
        key,
        cause: 'ciphertext shorter than its own framing',
      );
    }
    return (
      originalSize: geometry.originalSize,
      chunkCount: geometry.chunkCount,
      chunkSize: header.chunkSize,
      headerSize: header.headerSize,
      nonce: header.nonce,
    );
  }

  Future<Object> _resolveKey(String key, WriteOptions options) async {
    final encKey = options.encryptionKey ?? await _keyResolver?.resolveKey(key);
    if (encKey == null) {
      throw EncryptionKeyMissingError(key);
    }
    return encKey;
  }

  @override
  Future<MaterializedObject> materialize(
    String key, {
    bool decrypt = true,
    bool privateCopy = false,
  }) async {
    checkNotDisposed();
    await _openingStep();
    final innerMaterializer = _inner.capabilities.materializer;
    if (innerMaterializer == null) {
      throw CapabilityMissingError(
        key: key,
        capability: 'materializer',
        backend: _inner.runtimeType.toString(),
        needed:
            'a handle of an encrypted object needs the inner backend to '
            'hand one out',
      );
    }
    final info = await _inner.head(key);
    if (info == null) throw ObjectNotFoundError(key);

    final isEncrypted = info.metadata[metaEncrypted] == 'true';

    // Unencrypted or caller wants raw ciphertext — pass through.
    // `decrypt: false` on an encrypted file is a deliberate "give me the
    // ciphertext bytes" request; callers handle their own decryption or
    // simply need the raw blob for re-upload.
    if (!isEncrypted || !decrypt) {
      return innerMaterializer.materialize(
        key,
        decrypt: decrypt,
        privateCopy: privateCopy,
      );
    }

    // Encrypted + decrypt=true: the plaintext is a handle the plaintext store
    // makes (the inner backend's, when there is none), so this layer stores
    // no object and no key of its own.
    //
    // A shared handle is one decrypt of one version, held by this instance's
    // callers; an privateCopy one is a copy the caller owns.
    // An object with no etag has no version to share by, so it is decrypted
    // on each call and never shared.
    if (!privateCopy && info.etag != null) {
      final shared = await _materializeShared(key, info);
      if (shared != null) return shared;
    }
    return materializeStream(readStream(key), key: key);
  }

  /// A handle of [stream] from the plaintext store, or from the inner backend
  /// when there is none: the bytes are the caller's, and this layer stores
  /// nothing under [key].
  @override
  Future<MaterializedObject> materializeStream(
    Stream<List<int>> stream, {
    required String key,
  }) async {
    checkNotDisposed();
    await _openingStep();
    final store = _plaintextMaterializer ?? _inner.capabilities.materializer;
    if (store == null) {
      throw CapabilityMissingError(
        key: key,
        capability: 'materializer',
        backend: _inner.runtimeType.toString(),
        needed: 'a handle of bytes needs a store that hands one out',
      );
    }
    return store.materializeStream(stream, key: key);
  }

  /// A shared handle of the version [info] is the etag of, or null when the
  /// object changed while the handle was made, after [_fillRounds] attempts;
  /// the caller then decrypts it on its own.
  ///
  /// The handle is filled from the bytes the object held when the fill read
  /// it. A write that lands between the head and that read makes the bytes
  /// newer than the version, so the object is headed again after the fill:
  /// when its etag is the version's, the handle holds what the version names.
  Future<MaterializedObject?> _materializeShared(
    String key,
    ObjectInfo info,
  ) async {
    var seen = info;
    for (var round = 1; round <= _fillRounds; round++) {
      final handle = await _holdShared(key, seen);
      final after = await _inner.head(key);
      if (after?.etag == seen.etag) return handle;
      await handle.dispose();
      if (after == null) throw ObjectNotFoundError(key);
      seen = after;
    }
    return null;
  }

  /// Takes one caller's hold on the shared handle of [info]'s version,
  /// decrypting it first when this instance holds none. The hold ends with the
  /// returned handle's dispose.
  ///
  /// A caller that joined a fill which failed is not failed by it: it tries
  /// once more, as a fill of its own. The caller whose fill it was gets the
  /// error.
  Future<MaterializedObject> _holdShared(
    String key,
    ObjectInfo info, {
    bool retried = false,
  }) async {
    final id = (key, info.etag!);
    final joined = _shared[id];
    final live = joined ?? _startShared(id, key);
    live.holds++;
    final MaterializedObject handle;
    try {
      handle = await live.handle;
    } catch (error, stack) {
      await _releaseShared(id, live);
      if (joined != null && !retried) {
        return _holdShared(key, info, retried: true);
      }
      Error.throwWithStackTrace(error, stack);
    }
    var released = false;
    return _plaintextOf(handle, key, isSnapshot: true, () async {
      if (released) return;
      released = true;
      await _releaseShared(id, live);
    });
  }

  /// Starts the fill of the shared handle of [id] and registers it. A failed
  /// fill is removed as it fails, so no later caller joins it.
  _SharedPlaintext _startShared((String, String) id, String key) {
    late final _SharedPlaintext live;
    live = _SharedPlaintext(
      materializeStream(readStream(key), key: key).onError<Object>((
        error,
        stack,
      ) {
        if (identical(_shared[id], live)) _shared.remove(id);
        Error.throwWithStackTrace(error, stack);
      }),
    );
    _shared[id] = live;
    return live;
  }

  /// Takes one caller's hold off [live]. The last one removes the entry and
  /// disposes its handle.
  Future<void> _releaseShared(
    (String, String) id,
    _SharedPlaintext live,
  ) async {
    live.holds--;
    if (live.holds > 0) return;
    if (identical(_shared[id], live)) _shared.remove(id);
    final MaterializedObject handle;
    try {
      handle = await live.handle;
    } catch (_) {
      // The fill failed, so there is no handle to dispose.
      return;
    }
    await handle.dispose();
  }

  /// The plaintext that [handle] names in a store of plaintext, as the
  /// materialized form of [key].
  MaterializedObject _plaintextOf(
    MaterializedObject handle,
    String key,
    Future<void> Function() release, {
    required bool isSnapshot,
  }) {
    return switch (handle) {
      MaterializedFile(:final path, :final uri) => MaterializedFile(
        path: path,
        uri: uri,
        key: key,
        isSnapshot: isSnapshot,
        dispose: release,
      ),
      MaterializedUri(:final uri) => MaterializedUri(
        uri: uri,
        key: key,
        isSnapshot: isSnapshot,
        dispose: release,
      ),
    };
  }

  // ── Lifecycle ──

  @override
  String get disposeLabel => 'EncryptedBackend';

  @override
  Future<void> dispose() async {
    // Ownership rule: inner and plaintextMaterializer are caller-provided, so
    // their creators dispose them — this layer only arms its own guard.
    markDisposed();
    _shared.clear();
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

/// A range read that returned fewer bytes than the object it was made on
/// holds there: the object changed under it. Never leaves [EncryptedBackend].
final class _ShortRange implements Exception {
  const _ShortRange();
}

/// A decrypted handle one instance shares among the callers of one version of
/// an object. [handle] completes when the fill does; [holds] counts the
/// callers that hold it.
final class _SharedPlaintext {
  _SharedPlaintext(this.handle);

  final Future<MaterializedObject> handle;
  int holds = 0;
}

/// The mover [EncryptedBackend] offers over an inner backend that has one.
/// Clears the inner store and removes the encryption layer's own mark, so a
/// fresh opening runs the layer's rung again.
final class _EncryptedClearer implements StoreClearer {
  _EncryptedClearer(this._backend, this._inner);

  final EncryptedBackend _backend;
  final StoreClearer _inner;

  @override
  Future<void> clear() async {
    await _backend._openingStep();
    await _inner.clear();
    if (await _backend._inner.exists(encryptedStateKey)) {
      await _backend._inner.delete(encryptedStateKey);
    }
    _backend._opening = null;
    _backend._hidesOldTemps = false;
  }
}

final class _EncryptedMover implements ObjectMover {
  _EncryptedMover(this._backend, this._inner);

  final EncryptedBackend _backend;
  final ObjectMover _inner;

  @override
  Future<void> move(String sourceKey, String destKey) =>
      _backend._move(sourceKey, destKey, _inner);
}
