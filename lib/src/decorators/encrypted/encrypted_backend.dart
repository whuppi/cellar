import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/src/decorators/encrypted/object_encryptor.dart';
import 'package:cellar/src/decorators/encrypted/encryption_key_resolver.dart';
import 'package:cellar/src/core/backend_capabilities.dart';
import 'package:cellar/src/core/error_keys.dart';
import 'package:cellar/src/core/errors.dart';
import 'package:cellar/src/core/storage_backend.dart';
import 'package:cellar/src/core/dispose_guard.dart';
import 'package:cellar/src/core/key_queue.dart';
import 'package:cellar/src/core/list_page.dart';
import 'package:cellar/src/core/materialized_object.dart';
import 'package:cellar/src/core/metadata_validation.dart';
import 'package:cellar/src/core/object_info.dart';
import 'package:cellar/src/core/object_materializer.dart';
import 'package:cellar/src/core/object_mover.dart';
import 'package:cellar/src/core/reserved_metadata.dart';
import 'package:cellar/src/core/stored_bytes.dart';
import 'package:cellar/src/core/write_options.dart';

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
  /// Wrap [inner] with transparent encryption via [encryptor], resolving
  /// per-object keys through [keyResolver] (or explicit per-write keys).
  ///
  /// Throws [ArgumentError] for a [decryptCache] whose
  /// `capabilities.materializer` is null: a decrypted handle is a handle of
  /// the cache's entry, so the cache must be able to hand one out.
  EncryptedBackend({
    required StorageBackend inner,
    required ObjectEncryptor encryptor,
    EncryptionKeyResolver? keyResolver,
    StorageBackend? decryptCache,
    this.encryptByDefault = true,
  }) : _inner = inner,
       _encryptor = encryptor,
       _keyResolver = keyResolver,
       _decryptCache = decryptCache,
       _decryptMaterializer = _materializerOfCache(decryptCache);

  static ObjectMaterializer? _materializerOfCache(StorageBackend? cache) {
    if (cache == null) return null;
    final materializer = cache.capabilities.materializer;
    if (materializer == null) {
      throw ArgumentError.value(
        cache,
        'decryptCache',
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
    chunkStore: null,
    // The ciphertext is not bound to the storage key, so an object whose key
    // is the same on both sides moves as it is; see [_move].
    mover: switch (_inner.capabilities.mover) {
      final inner? => _EncryptedMover(this, inner),
      null => null,
    },
    // The listing is the inner backend's with the decrypt temps hidden, so
    // its reports are too, and a size is the stored ciphertext's.
    storedBytes: switch (_inner.capabilities.storedBytes) {
      final inner? => _VisibleStoredBytes(inner),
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
    // backend (or the decrypt cache) to hand out handles.
    materializer: _inner.capabilities.materializer == null ? null : this,
    // The bytes live where the inner backend puts them.
    persistence: _inner.capabilities.persistence,
  );

  /// Reserved marker for one-shot plaintext temps written by [materialize].
  /// Keys containing this marker are hidden from [list] and swept on the
  /// first materialize after a crash — do not use it in your own key names
  /// (same reservation idea as ChunkedBackend's `__manifest` suffix).
  static const String decryptTempMarker = '.__decrypted.';

  /// Marker separating the escaped object key from the version tag in
  /// reusable decrypt-cache entries.
  static const String _cacheEntryMarker = '.dec.';

  /// Monotonic disambiguator so concurrent fresh decrypts of the same key
  /// in the same microsecond never collide.
  static int _freshCounter = 0;

  final StorageBackend _inner;

  /// Holds a key across the steps of an operation that changes it in more
  /// than one call of [_inner].
  final KeyQueue _queue = KeyQueue();
  final ObjectEncryptor _encryptor;
  final EncryptionKeyResolver? _keyResolver;

  /// In-flight decrypt-cache fills keyed by cache key. Concurrent
  /// materialize calls for the same object version share one decrypt
  /// instead of racing writes to the same cache entry (a torn read for
  /// whoever materializes the half-written entry).
  final Map<String, Future<void>> _cacheFills = {};

  /// Live shared handles per cache key. The entry is removed when the count
  /// returns to zero; the count is read and changed inside `_queue.run` of
  /// the cache key.
  final Map<String, int> _cacheHolds = {};

  /// How often a shared materialize fills an entry that another instance
  /// removed between the check and the handle.
  static const int _cacheFillRounds = 3;

  /// Memoized crash-leftover sweep — see [_sweepDecryptTemps].
  Future<void>? _tempSweep;

  /// Optional store for decrypted plaintext. When provided,
  /// [materialize] with `decrypt: true, exclusive: false` writes the
  /// decrypted bytes here keyed by `{key}+{mtime}`; calls for the same file
  /// version share the entry while a handle of it is held, and the last
  /// dispose removes it. When null, every materialize call decrypts fresh
  /// into a temp via the inner backend.
  ///
  /// The cache is itself a [StorageBackend] — typically a
  /// `FileSystemBackend` rooted at a cache directory on native, or a
  /// dedicated `IndexedDbBackend` database on web.
  final StorageBackend? _decryptCache;

  /// What hands out handles of the entries of [_decryptCache], present
  /// exactly when the cache is.
  final ObjectMaterializer? _decryptMaterializer;

  /// Default encryption policy when [WriteOptions.encrypt] is null.
  final bool encryptByDefault;

  // ── Write ──

  @override
  Future<void> write(
    String key,
    Uint8List bytes, [
    WriteOptions options = const WriteOptions(),
  ]) async {
    checkNotDisposed();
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
        metaEncrypted: 'true',
        metaOriginalSize: bytes.length.toString(),
      },
      ifAbsent: options.ifAbsent,
      ifMatch: options.ifMatch,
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
            metaEncrypted: 'true',
            if (chunkSize > 0) metaEncryptionChunkSize: chunkSize.toString(),
          },
          ifAbsent: options.ifAbsent,
          ifMatch: options.ifMatch,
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
  Stream<List<int>> readStream(String key) async* {
    checkNotDisposed();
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
        if (!_mayBeAChange(error)) rethrow;
        failure = error;
        failureStack = stack;
      }
      final after = await _inner.head(key);
      final unchanged =
          after != null &&
          after.size == before.size &&
          after.lastModified == before.lastModified;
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
    final info = await _inner.head(key);
    if (info == null) return null;

    // For encrypted files, report the PLAINTEXT size — ObjectInfo.size is
    // a logical-size guarantee. The metadata first (no byte reads): the
    // size a buffered write stored, else the size that follows from the
    // chunk size a streamed write stored; otherwise resolve from the header
    // / ciphertext framing. A header that can't even parse means the object
    // can't be decrypted at all — surface that as corruption instead of
    // quietly reporting ciphertext size.
    if (info.metadata[metaEncrypted] == 'true') {
      final named = _namedSize(info, strict: true);
      if (named != null) return _asSeen(info, size: named);
      final g = await _resolveGeometry(key, info);
      return _asSeen(info, size: g.originalSize);
    }

    return info;
  }

  /// The plaintext size the metadata of the encrypted object [info] names,
  /// with no byte read: [metaOriginalSize] (a buffered write, and a streamed
  /// one an older version stored), else the size that follows from
  /// [metaEncryptionChunkSize] and the stored length. Null when it names
  /// neither. A chunk size over a stored length shorter than its own framing
  /// throws [CorruptedObjectError] when [strict], and names nothing otherwise.
  int? _namedSize(ObjectInfo info, {required bool strict}) {
    final original = int.tryParse(info.metadata[metaOriginalSize] ?? '');
    if (original != null) return original;
    final chunkSize = int.tryParse(
      info.metadata[metaEncryptionChunkSize] ?? '',
    );
    if (chunkSize == null || chunkSize <= 0) return null;
    final geometry = _framedGeometry(
      storedSize: info.size,
      chunkSize: chunkSize,
      headerSize: _encryptor.headerSize,
      macSize: _encryptor.chunkMacSize,
    );
    if (geometry != null) return geometry.originalSize;
    if (!strict) return null;
    throw CorruptedObjectError(
      info.key,
      cause: 'ciphertext shorter than its own framing',
    );
  }

  /// [info] as a caller sees it: an encrypted object's metadata holds only
  /// what the caller wrote, since [encryptedMetadataNames] are this layer's
  /// own, and [ObjectInfo.encrypted] says what they said.
  /// [size] replaces the stored (ciphertext) size.
  ObjectInfo _asSeen(ObjectInfo info, {required int size}) => info.copyWith(
    size: size,
    metadata: _withoutOwnNames(info.metadata),
    encrypted: true,
  );

  Map<String, String> _withoutOwnNames(Map<String, String> metadata) => {
    for (final entry in metadata.entries)
      if (!encryptedMetadataNames.contains(entry.key)) entry.key: entry.value,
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
  Future<bool> exists(String key) {
    checkNotDisposed();
    return _inner.exists(key);
  }

  // ── Delete ──

  @override
  Future<void> delete(String key, {String? ifMatch}) {
    checkNotDisposed();
    return _queue.run(key, () => _inner.delete(key, ifMatch: ifMatch));
  }

  @override
  Future<void> deletePrefix(String prefix) {
    checkNotDisposed();
    return _inner.deletePrefix(prefix);
  }

  // ── List ──

  /// Lists with PLAINTEXT sizes where the metadata carries them: the size a
  /// buffered write stored, or the one that follows from the chunk size a
  /// streamed write stored.
  ///
  /// Unlike [head], list() never probes file headers — one byte-read per
  /// entry would make directory listings O(total content). The rare
  /// crash-window entry that names neither, and an entry whose stored length
  /// is shorter than its own framing, report their ciphertext size here;
  /// call [head] on it for the derived exact size, or the corruption.
  @override
  Future<List<ObjectInfo>> list(String prefix) async {
    checkNotDisposed();
    final objects = await _inner.list(prefix);

    return objects
        // One-shot plaintext temps are internal bookkeeping, not user
        // objects — a crash can leave one behind until the next sweep.
        .where((info) => !info.key.contains(decryptTempMarker))
        // Correct sizes for encrypted files using their metadata.
        .map((info) {
          if (info.metadata[metaEncrypted] == 'true') {
            return _asSeen(
              info,
              size: _namedSize(info, strict: false) ?? info.size,
            );
          }
          return info;
        })
        .toList();
  }

  /// A page of the inner backend's, with the same keys hidden as in [list].
  /// An entry's [ObjectEntry.storedBytes] is what the inner backend stores,
  /// ciphertext included: reading the plaintext size takes the object's
  /// metadata, which a page does not read.
  @override
  Future<ListPage> listPage(
    String prefix, {
    String? cursor,
    required int limit,
  }) async {
    checkNotDisposed();
    final page = await _inner.listPage(prefix, cursor: cursor, limit: limit);
    return ListPage(
      entries: [
        for (final entry in page.entries)
          if (!entry.key.contains(decryptTempMarker)) entry,
      ],
      cursor: page.cursor,
    );
  }

  // ── Copy ──

  @override
  Future<void> copy(String sourceKey, String destKey) {
    checkNotDisposed();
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
  Future<void> _move(String sourceKey, String destKey, ObjectMover inner) {
    checkNotDisposed();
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
    _refuseOwnNames(key, metadata);
    // Preserve the internal encryption names. metadata is REPLACED, not
    // merged, so passing only user metadata would strip
    // [encryptedMetadataNames] — leaving readStream, readRange, and head
    // unable to tell the object is encrypted, handing back ciphertext as
    // plaintext. The head and the update are one step of the key's queue.
    return _queue.run(key, () async {
      final info = await _inner.head(key);
      if (info == null || info.metadata[metaEncrypted] != 'true') {
        return _inner.replaceMetadata(
          key,
          contentType: contentType,
          metadata: metadata,
          ifMatch: ifMatch,
        );
      }
      return _inner.replaceMetadata(
        key,
        contentType: contentType,
        metadata: {
          ...metadata,
          for (final name in encryptedMetadataNames)
            if (info.metadata[name] case final value?) name: value,
        },
        ifMatch: ifMatch,
      );
    });
  }

  // ── Private helpers ──

  /// Resolve the chunk geometry (plaintext size + chunk count) of the
  /// encrypted object at [key]. [info] is the INNER head — `info.size`
  /// is the ciphertext size.
  ///
  /// Truth chain:
  /// 1. The file header's `originalSize`, when > 0 (buffered writes).
  /// 2. The metadata's `originalSize` (a streamed write of an older
  ///    version, after the metadata patch that ended it).
  /// 3. Derived from the ciphertext length and the header's chunk size,
  ///    which every streamed object of this version, and an older one whose
  ///    metadata patch never ran, is read by. The framing is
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

    var originalSize = header.originalSize > 0
        ? header.originalSize
        : int.tryParse(info.metadata[metaOriginalSize] ?? '') ?? 0;
    var chunkCount = originalSize > 0
        ? (originalSize + header.chunkSize - 1) ~/ header.chunkSize
        : header.chunkCount;

    if (originalSize == 0 &&
        header.chunkSize > 0 &&
        info.size - header.headerSize > 0) {
      final derived = _framedGeometry(
        storedSize: info.size,
        chunkSize: header.chunkSize,
        headerSize: header.headerSize,
        macSize: _encryptor.chunkMacSize,
      );
      if (derived == null) {
        throw CorruptedObjectError(
          key,
          cause: 'ciphertext shorter than its own framing',
        );
      }
      originalSize = derived.originalSize;
      chunkCount = derived.chunkCount;
    }

    return (
      originalSize: originalSize,
      chunkCount: chunkCount,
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
    bool exclusive = false,
  }) async {
    checkNotDisposed();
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
        exclusive: exclusive,
      );
    }

    // Encrypted + decrypt=true. Plaintext doesn't live on disk — we must
    // stream-decrypt to a platform-local location. Two paths:
    //
    // 1. _decryptCache present → shared entries are content-addressed by
    //    {key, mtime, size}, shared while a handle holds them and deleted at
    //    the last dispose; exclusive entries are
    //    one-shot keys the caller owns, deleted on dispose. Either way the
    //    plaintext lands in the cache — the one store the app designated
    //    for plaintext-at-rest — never in the primary store.
    //
    // 2. _decryptCache absent → one-shot plaintext temp in the INNER
    //    backend under the reserved [decryptTempMarker] namespace (hidden
    //    from list(), crash leftovers swept on the next materialize).
    //    Every call re-decrypts. Correct, just not reused.
    final cache = _decryptCache;
    final cacheMaterializer = _decryptMaterializer;
    try {
      await _sweepDecryptTemps();
      if (cache != null && cacheMaterializer != null && !exclusive) {
        return await _materializeViaCache(cache, cacheMaterializer, key, info);
      }
      return await _materializeFresh(key, innerMaterializer);
    } on StorageError catch (error, stack) {
      // The plaintext copy lives under a key of this layer's own (a cache
      // key, a temp under the reserved marker); the caller asked for [key].
      if (error.key == null || error.key == key) rethrow;
      Error.throwWithStackTrace(rekeyed(error, key), stack);
    }
  }

  /// Stream-decrypt into [cache] at a content-addressed key and materialize
  /// from the cache. While a handle of the same {key, mtime, size} is held,
  /// further calls reuse the entry — no re-decrypt. The entry is removed at
  /// the last dispose, so no plaintext stays at rest.
  Future<MaterializedObject> _materializeViaCache(
    StorageBackend cache,
    ObjectMaterializer cacheMaterializer,
    String key,
    ObjectInfo info,
  ) async {
    final cacheKey = _decryptCacheKey(key, info);
    final MaterializedObject handle;
    try {
      handle = await _queue.run(cacheKey, () async {
        _cacheHolds[cacheKey] = (_cacheHolds[cacheKey] ?? 0) + 1;
        for (var round = 1; ; round++) {
          if (!await cache.exists(cacheKey)) {
            // Single-flight: concurrent misses for the same version share
            // one fill. Without this, the second caller can see exists()
            // flip true while the first is still streaming and materialize
            // a torn entry.
            await (_cacheFills[cacheKey] ??=
                _fillDecryptCache(
                  cache,
                  key,
                  cacheKey,
                  // The cleanup must not hand the removed future back to
                  // whenComplete: whenComplete AWAITS a future returned by
                  // its callback, and Map.remove returns the very future
                  // being completed — this future would wait on itself,
                  // forever.
                ).whenComplete(() {
                  unawaited(_cacheFills.remove(cacheKey));
                }));
          }
          try {
            return await cacheMaterializer.materialize(
              cacheKey,
              exclusive: false,
            );
          } on ObjectNotFoundError {
            // Another instance removed the entry between the check and the
            // call: fill it again.
            if (round == _cacheFillRounds) rethrow;
          }
        }
      });
    } catch (_) {
      await _releaseCacheHold(cache, cacheKey);
      rethrow;
    }
    // What the cache hands out for its entry, a snapshot or its own file: the
    // entry itself is reaped by a rewrite of the object and removed at the
    // last dispose.
    return _plaintextOf(handle, key, isSnapshot: handle.isSnapshot, () async {
      await handle.dispose();
      await _releaseCacheHold(cache, cacheKey);
    });
  }

  /// Takes one hold off [cacheKey]; at zero the entry is removed. A failed
  /// delete is left to the sweep at the next open.
  Future<void> _releaseCacheHold(StorageBackend cache, String cacheKey) =>
      _queue.run(cacheKey, () async {
        final holds = (_cacheHolds[cacheKey] ?? 1) - 1;
        if (holds > 0) {
          _cacheHolds[cacheKey] = holds;
          return;
        }
        _cacheHolds.remove(cacheKey);
        try {
          await cache.delete(cacheKey);
        } on StorageError {
          // Best-effort — the sweep at open removes what is left.
        }
      });

  /// Removes every plaintext entry of the decrypt cache: what a process that
  /// died left there. Does nothing without a cache. A handle that another
  /// live instance holds is not disturbed where the cache hands out snapshots
  /// (`MaterializedObject.isSnapshot`); that instance decrypts again at its
  /// next `materialize`.
  Future<void> sweepDecryptCache() async {
    checkNotDisposed();
    await _decryptCache?.deletePrefix('');
  }

  /// Reap superseded cache entries for [key], then stream-decrypt the
  /// current version into [cacheKey].
  ///
  /// The reap is what bounds cache growth: the version tag changes on
  /// every rewrite of the object, and nothing else ever deletes the
  /// entries for older versions.
  Future<void> _fillDecryptCache(
    StorageBackend cache,
    String key,
    String cacheKey,
  ) async {
    await cache.deletePrefix(_decryptCacheNamespace(key));
    await cache.writeStream(
      cacheKey,
      readStream(key), // transparent decrypt
      const WriteOptions(encrypt: false, metadata: {'source': 'decrypt-cache'}),
    );
  }

  /// Stream-decrypt into a one-shot plaintext entry the caller owns.
  /// The entry is deleted as soon as the store's handle is a snapshot, else
  /// on dispose, so no decrypted bytes linger.
  ///
  /// The entry goes to the decrypt cache when one is configured (the
  /// app's designated plaintext area); only when there is no cache does
  /// it fall back to the inner store, under the reserved
  /// [decryptTempMarker] namespace.
  Future<MaterializedObject> _materializeFresh(
    String key,
    ObjectMaterializer innerMaterializer,
  ) async {
    final store = _decryptCache ?? _inner;
    final freshKey = _freshDecryptKey(key, flat: _decryptCache != null);
    await store.writeStream(
      freshKey,
      readStream(key),
      const WriteOptions(encrypt: false, metadata: {'source': 'decrypt-fresh'}),
    );
    // Zero-copy handle: freshKey is unique and known only to this call, so
    // the entry is exclusive by construction — asking the store for an
    // exclusive materialize would just write the plaintext to disk a
    // second time.
    final handle = await (_decryptMaterializer ?? innerMaterializer)
        .materialize(
          freshKey,
          decrypt: false, // we just wrote plaintext directly
          exclusive: false,
        );
    // A file of its own, under a key nothing else writes: a snapshot.
    //
    // A snapshot keeps its bytes when the entry goes, so the entry goes now
    // and the plaintext is in the store only for the length of this call.
    // Any other handle needs the entry until it is disposed.
    //
    // These are one-shot temps never meant to outlive the caller's use; if a
    // delete fails the sweep on the next materialize reclaims it.
    Future<void> deleteEntry() async {
      try {
        await store.delete(freshKey);
      } on StorageError {
        // Best-effort — the crash sweep is the safety net.
      }
    }

    if (handle.isSnapshot) {
      await deleteEntry();
      return _plaintextOf(handle, key, isSnapshot: true, handle.dispose);
    }
    // The entry is this handle's file: the sweep of another instance of the
    // layer can remove it, so it is no snapshot.
    return _plaintextOf(handle, key, isSnapshot: false, () async {
      await handle.dispose();
      await deleteEntry();
    });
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
      MaterializedFile(:final path) => MaterializedFile(
        path: path,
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

  /// Delete crash leftovers under the [decryptTempMarker] namespace, in the
  /// decrypt cache and, when there is one, in the inner store too: where a
  /// layer without a cache left its one-shot temps.
  ///
  /// Runs once per backend instance, on the first materialize (apps that
  /// never materialize pay nothing). Memoized as a future so a concurrent
  /// first-materialize waits for the sweep instead of racing it — a temp
  /// written mid-sweep could otherwise be reclaimed while still in use.
  Future<void> _sweepDecryptTemps() => _tempSweep ??= () async {
    // By pages of keys: the walk reads no object's metadata, whatever the
    // store holds.
    for (final store in [?_decryptCache, _inner]) {
      String? cursor;
      do {
        final page = await store.listPage(
          '',
          cursor: cursor,
          limit: _tempSweepPage,
        );
        for (final entry in page.entries) {
          if (!entry.key.contains(decryptTempMarker)) continue;
          try {
            await store.delete(entry.key);
          } on StorageError {
            // Best-effort — an undeletable leftover is retried on the
            // next instance's sweep.
          }
        }
        cursor = page.cursor;
      } while (cursor != null);
    }
  }();

  /// Keys read at once by [_sweepDecryptTemps].
  static const int _tempSweepPage = 500;

  /// Content-addressed cache key — stable across calls for the same file
  /// version, superseded (and reaped) when the file is rewritten.
  ///
  /// The object key is folded into a single flat segment via an injective
  /// escape (`_` → `__`, then `/` → `_s`): distinct keys can never share
  /// a cache entry (`a/b` → `a_sb`, `a_b` → `a__b`), and all versions of
  /// one key share a reap-able namespace prefix.
  String _decryptCacheKey(String key, ObjectInfo info) {
    final version = '${info.lastModified.microsecondsSinceEpoch}-${info.size}';
    return '${_decryptCacheNamespace(key)}$version';
  }

  /// The cache-key prefix shared by every version of [key]'s entries.
  String _decryptCacheNamespace(String key) =>
      '${_escapeKey(key)}$_cacheEntryMarker';

  /// Injective flat-segment escape. `__` in the output can only come from
  /// a literal `_`, and `_s` only from `/`, so decoding is unambiguous —
  /// no two storage keys map to the same escaped form.
  String _escapeKey(String key) =>
      key.replaceAll('_', '__').replaceAll('/', '_s');

  /// Unique one-shot plaintext key for a single materialize call.
  ///
  /// [flat] callers (decrypt cache) get the escaped single-segment form;
  /// inner-store temps stay a sibling of the original key so they live
  /// next to it on disk.
  String _freshDecryptKey(String key, {required bool flat}) {
    final base = flat ? _escapeKey(key) : key;
    final ts = DateTime.now().microsecondsSinceEpoch;
    return '$base$decryptTempMarker$ts-${_freshCounter++}';
  }

  // ── Lifecycle ──

  @override
  String get disposeLabel => 'EncryptedBackend';

  @override
  Future<void> dispose() async {
    // Ownership rule: inner and decryptCache are caller-provided, so
    // their creators dispose them — this layer only arms its own guard.
    markDisposed();
    _cacheFills.clear();
    _cacheHolds.clear();
  }
}

/// The plaintext size and chunk count of an object stored as `header + N ×
/// (chunk + MAC)` with a short final unit, from its [storedSize] alone.
///
/// A final unit of exactly one MAC is a legal empty final chunk — the
/// encoding of a zero-byte file, since every file carries at least one chunk.
/// Null when [storedSize] is shorter than the header and one MAC, or ends
/// inside the MAC of its last unit: the object is shorter than its own
/// framing. Truncation forgery is not this check's job; chunk MAC
/// verification catches it. [chunkSize] must be above zero.
({int originalSize, int chunkCount})? _framedGeometry({
  required int storedSize,
  required int chunkSize,
  required int headerSize,
  required int macSize,
}) {
  final payload = storedSize - headerSize;
  if (payload < macSize) return null;
  final unit = chunkSize + macSize;
  final chunkCount = (payload + unit - 1) ~/ unit;
  final lastUnit = payload - (chunkCount - 1) * unit;
  if (lastUnit < macSize) return null;
  return (
    originalSize: (chunkCount - 1) * chunkSize + (lastUnit - macSize),
    chunkCount: chunkCount,
  );
}

/// A range read that returned fewer bytes than the object it was made on
/// holds there: the object changed under it. Never leaves [EncryptedBackend].
final class _ShortRange implements Exception {
  const _ShortRange();
}

/// The reports of an inner backend, without the notices and changes of keys that
/// [EncryptedBackend.listPage] hides.
final class _VisibleStoredBytes implements StoredBytesReporter {
  _VisibleStoredBytes(this._inner);

  final StoredBytesReporter _inner;

  @override
  void Function() listen(void Function(StoredBytesReport report) onReport) {
    return _inner.listen((report) {
      final key = switch (report) {
        StoredBytesChanged() => report.key,
        StoredBytesChanging() => report.key,
        StoredBytesUnknown() => null,
      };
      if (key != null && key.contains(EncryptedBackend.decryptTempMarker)) {
        return;
      }
      onReport(report);
    });
  }
}

/// The mover [EncryptedBackend] offers over an inner backend that has one.
final class _EncryptedMover implements ObjectMover {
  _EncryptedMover(this._backend, this._inner);

  final EncryptedBackend _backend;
  final ObjectMover _inner;

  @override
  Future<void> move(String sourceKey, String destKey) =>
      _backend._move(sourceKey, destKey, _inner);
}
