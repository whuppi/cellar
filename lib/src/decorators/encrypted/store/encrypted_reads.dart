import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/contract/list_page.dart';
import 'package:cellar/src/contract/object_info.dart';
import 'package:cellar/src/contract/storage_backend.dart';
import 'package:cellar/src/decorators/encrypted/encryption_key_resolver.dart';
import 'package:cellar/src/decorators/encrypted/object_encryptor.dart';
import 'package:cellar/src/decorators/encrypted/store/encrypted_opening.dart';
import 'package:cellar/src/decorators/encrypted/store/seen_info.dart';
import 'package:cellar/src/decorators/encrypted/store/stream_cipher.dart';

/// A range read that returned fewer bytes than the object it was made on
/// holds there: the object changed under it. Never leaves `EncryptedBackend`.
final class _ShortRange implements Exception {
  const _ShortRange();
}

/// Reads and lists objects in plaintext.
final class EncryptedReads {
  /// Made once by the backend, after the parts it works with.
  EncryptedReads({
    required this._cipher,
    required this._opening,
    required this._seen,
    required this.checkNotDisposed,
    required this._inner,
    required this._encryptor,
    required this._keyResolver,
  });
  final StreamCipher _cipher;
  final EncryptedOpening _opening;
  final SeenInfo _seen;

  /// Throws a [StateError] once the backend is disposed.
  final void Function() checkNotDisposed;
  final StorageBackend _inner;
  final ObjectEncryptor _encryptor;
  final EncryptionKeyResolver? _keyResolver;

  /// What `EncryptedBackend.read` does.
  Future<Uint8List> read(String key) async {
    checkNotDisposed();
    await _opening.ready(key);
    for (var attempt = 1; ; attempt++) {
      var info = await _inner.head(key);
      if (info == null) throw ObjectNotFoundError(key);
      final raw = await _inner.read(key);
      Object? damage;
      StackTrace? damageStack;
      try {
        info = _seen.judgedBySizes(info) ?? _seen.judged(info, raw);
        final recorded = _recorded(info);
        // The record and the first bytes agree on a plain object without a
        // header and on an encrypted one with it: nothing more is read.
        if (recorded == _encryptor.isEncrypted(raw)) {
          return recorded ? await _decryptWhole(key, info, raw) : raw;
        }
      } on StorageError catch (error, stack) {
        damage = error;
        damageStack = stack;
      }
      // They disagree: the object was replaced between the head and the body,
      // it is damaged, or it is a plain object that begins like a ciphertext.
      // The head again tells which: a new version starts the read over.
      if (await _changedSince(info!)) {
        if (attempt >= _replaceAttempts) {
          throw ReadError(key, cause: 'the object kept being replaced');
        }
        continue;
      }
      if (damage != null) Error.throwWithStackTrace(damage, damageStack!);
      if (!_recorded(info) || _seen.claims(info)) return raw;
      throw CorruptedObjectError(
        key,
        cause: 'the record says encrypted, and the bytes have no header',
      );
    }
  }

  /// Whether the key of [info] holds another version by now. The identity of a
  /// version is its etag. A time and a size only stand in for it on a backend
  /// that keeps no etags.
  Future<bool> _changedSince(ObjectInfo info) async {
    final now = await _inner.head(info.key);
    if (now == null) return true;
    return info.etag != null && now.etag != null
        ? now.etag != info.etag
        : now.size != info.size || now.lastModified != info.lastModified;
  }

  /// How many times a read starts over when its object is replaced under it:
  /// the first attempt and three more.
  static const int _replaceAttempts = 4;

  /// The plaintext of [raw], the whole body of the encrypted object [info].
  Future<Uint8List> _decryptWhole(
    String key,
    ObjectInfo info,
    Uint8List raw,
  ) async {
    final encKey = await _keyResolver?.resolveKey(key);
    // The object is encrypted but no key resolved. Returning the ciphertext
    // here would hand a caller raw encrypted bytes as if they were plaintext —
    // a silent data-integrity hole. Fail loudly instead.
    if (encKey == null) throw EncryptionKeyMissingError(key);
    if (raw.length < _encryptor.headerSize) {
      throw CorruptedObjectError(key, cause: cutToHeader);
    }

    final size = _seen.geometryIn(info, _headerOf(raw)).originalSize;
    void checkSize(int read) {
      if (read != size) throw _otherLength(key, size, read);
    }

    // A streaming write leaves a provisional header (originalSize == 0); the
    // true size is not in the header. decryptBytes trusts only the header, so
    // for provisional headers cut the bytes already read into chunks the way
    // [readStream] does, without a second read of the inner object.
    if (_encryptor.parseHeader(raw).originalSize > 0) {
      final plain = await _encryptor.decryptBytes(raw, encKey);
      checkSize(plain.length);
      return plain;
    }
    final builder = BytesBuilder(copy: false);
    await for (final chunk in _cipher.decrypting(
      key,
      Stream.value(raw),
      recorded: true,
      namesEmpty: _seen.namesEmpty(info),
    )) {
      builder.add(chunk);
    }
    checkSize(builder.length);
    return builder.takeBytes();
  }

  /// Whether the record [info] says its object is encrypted: the one
  /// authority on it.
  bool _recorded(ObjectInfo info) => _seen.isEncrypted(info);

  /// What `EncryptedBackend.readStream` does.
  Stream<List<int>> readStream(String key) {
    return _readStreamWhenReady(key, _opening.forStream(key));
  }

  Stream<List<int>> _readStreamWhenReady(
    String key,
    Future<void>? ready,
  ) async* {
    checkNotDisposed();
    if (ready != null) await ready;
    for (var attempt = 1; ; attempt++) {
      var info = await _inner.head(key);
      if (info == null) throw ObjectNotFoundError(key);
      // The first bytes are held until the record and they agree, so nothing
      // reaches the listener that a restart would take back.
      final pieces = StreamIterator<List<int>>(_inner.readStream(key));
      final held = BytesBuilder(copy: false);
      while (held.length < _encryptor.headerSize && await pieces.moveNext()) {
        held.add(pieces.current);
      }
      final first = held.takeBytes();
      Stream<List<int>> whole() async* {
        try {
          if (first.isNotEmpty) yield first;
          while (await pieces.moveNext()) {
            yield pieces.current;
          }
        } finally {
          await pieces.cancel();
        }
      }

      var recorded = false;
      var agree = false;
      int? size;
      Object? damage;
      StackTrace? damageStack;
      try {
        info = _seen.judgedBySizes(info) ?? _seen.judged(info, first);
        recorded = _recorded(info);
        agree = recorded == _encryptor.isEncrypted(first);
        if (recorded && agree && first.length >= _encryptor.headerSize) {
          size = _seen.geometryIn(info, _headerOf(first)).originalSize;
        }
      } on StorageError catch (error, stack) {
        damage = error;
        damageStack = stack;
      } on Object catch (error, stack) {
        await pieces.cancel();
        Error.throwWithStackTrace(error, stack);
      }
      if (agree && damage == null) {
        yield* recorded ? _decrypted(info!, whole(), size) : whole();
        return;
      }
      if (await _changedSince(info!)) {
        await pieces.cancel();
        if (attempt >= _replaceAttempts) {
          throw ReadError(key, cause: 'the object kept being replaced');
        }
        continue;
      }
      if (damage != null) {
        await pieces.cancel();
        Error.throwWithStackTrace(damage, damageStack!);
      }
      if (!recorded || _seen.claims(info)) {
        yield* whole();
        return;
      }
      await pieces.cancel();
      throw CorruptedObjectError(
        key,
        cause: 'the record says encrypted, and the bytes have no header',
      );
    }
  }

  Uint8List _headerOf(Uint8List first) =>
      Uint8List.sublistView(first, 0, _encryptor.headerSize);

  CorruptedObjectError _otherLength(String key, int size, int read) =>
      CorruptedObjectError(
        key,
        cause: 'the object holds $size bytes, and the read gave $read',
      );

  /// The plaintext of the encrypted object [info] from its bytes [source]. A
  /// stream that ends at another length than [size] is damage, unless the key
  /// holds another version by then.
  Stream<List<int>> _decrypted(
    ObjectInfo info,
    Stream<List<int>> source,
    int? size,
  ) async* {
    var read = 0;
    await for (final piece in _cipher.decrypting(
      info.key,
      source,
      recorded: true,
      namesEmpty: _seen.namesEmpty(info),
    )) {
      read += piece.length;
      yield piece;
    }
    if (size == null || read == size || await _changedSince(info)) return;
    throw _otherLength(info.key, size, read);
  }

  /// How many times [readRange] starts over when the object changes under it.
  static const int _rangeAttempts = 4;

  /// What `EncryptedBackend.readRange` does.
  Future<Uint8List> readRange(
    String key, {
    required int start,
    required int length,
  }) async {
    checkNotDisposed();
    await _opening.ready(key);
    Object? earlier;
    for (var attempt = 0; attempt < _rangeAttempts; attempt++) {
      final before = await _seen.head(key);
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
      final unchanged = !await _changedSince(before);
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
    Future<Uint8List> plainRange() async {
      final plain = await _inner.readRange(key, start: start, length: length);
      final expected = _rangeLength(info.size, start, length);
      if (plain.length < expected) throw const _ShortRange();
      return plain;
    }

    if (!_recorded(info)) return plainRange();

    final encKey = await _keyResolver?.resolveKey(key);
    if (encKey == null) throw EncryptionKeyMissingError(key);

    final headerBytes = await _inner.readRange(
      key,
      start: 0,
      length: _encryptor.headerSize,
    );
    if (!_encryptor.isEncrypted(headerBytes)) {
      if (_seen.claims(info)) return plainRange();
      throw CorruptedObjectError(
        key,
        cause: 'the record says encrypted, and the bytes have no header',
      );
    }

    if (headerBytes.length < _encryptor.headerSize) {
      throw CorruptedObjectError(key, cause: cutToHeader);
    }

    final g = await _seen.geometry(key, info);
    Future<Uint8List> chunk(int i) async {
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

      return _encryptor.decryptChunk(
        chunkData,
        encKey,
        g.nonce,
        i,
        isFinalChunk: isLastChunk,
      );
    }

    // A start at or past the end answers no bytes. Where the end is follows from
    // the stored length, which nothing has verified, so the chunk that ends
    // there must say that it is the last one: an object cut between two chunks
    // would answer no bytes for the ones it lost. An object that is its header
    // alone has no chunk.
    if (start >= g.originalSize) {
      if (length > 0 && info.size > g.headerSize) await chunk(g.chunkCount - 1);
      return Uint8List(0);
    }

    // Chunk-aware range read — only decrypt overlapping chunks
    final firstChunk = start ~/ g.chunkSize;
    final lastChunk = (start + length - 1) ~/ g.chunkSize;

    final buffer = BytesBuilder(copy: false);
    for (var i = firstChunk; i <= lastChunk && i < g.chunkCount; i++) {
      buffer.add(await chunk(i));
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

  /// What `EncryptedBackend.head` does.
  Future<ObjectInfo?> head(String key) async {
    checkNotDisposed();
    await _opening.ready(key);
    for (var attempt = 0; attempt < _rangeAttempts; attempt++) {
      final before = await _seen.head(key, ask: false);
      if (before == null) return null;
      if (!_seen.needsHeader(before)) return _seen.of(before);
      final seen = await _seen.seenInfoOf(before);
      if (seen != null) return seen;
    }
    throw ReadError(key, cause: 'the object kept changing while it was read');
  }

  /// What `EncryptedBackend.exists` does.
  Future<bool> exists(String key) async {
    checkNotDisposed();
    await _opening.ready(key);
    return _inner.exists(key);
  }

  /// What `EncryptedBackend.walk` does.
  Stream<ObjectEntry> walk(String prefix, {bool withInfo = false}) {
    return _walkWhenReady(
      prefix,
      withInfo: withInfo,
      ready: _opening.forStream(prefix),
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
        .where((entry) => !_opening.hides(entry.key))
        .asyncExpand((entry) async* {
          final listed = withInfo ? await _listedEntry(entry) : entry;
          if (listed != null) yield listed;
        });
  }

  /// What `EncryptedBackend.listPage` does.
  Future<ListPage> listPage(
    String prefix, {
    String? cursor,
    required int limit,
    bool withInfo = false,
  }) async {
    checkNotDisposed();
    await _opening.ready(prefix);
    final page = await _inner.listPage(
      prefix,
      cursor: cursor,
      limit: limit,
      withInfo: withInfo,
    );
    final entries = <ObjectEntry>[];
    for (final entry in page.entries) {
      if (_opening.hides(entry.key)) continue;
      final listed = withInfo ? await _listedEntry(entry) : entry;
      if (listed != null) entries.add(listed);
    }
    return ListPage(entries: entries, cursor: page.cursor);
  }

  /// [entry] with its information, as a listing gives it. The entry describes
  /// the version its information describes: the plaintext size of an object
  /// whose metadata names none comes from a header read pinned to the listed
  /// etag ([SeenInfo.seenInfoOf]). When the key holds another version by then,
  /// the whole entry is rebuilt from [head], and dropped when the key is gone.
  /// An object whose information cannot be read ([isUnreadableInfo]) is listed
  /// with a null info, and `head` names the error.
  Future<ObjectEntry?> _listedEntry(ObjectEntry entry) async {
    final listed = entry.info;
    if (listed == null) return entry;
    try {
      final settled = _seen.judgedBySizes(listed, ask: false);
      if (settled == null) {
        final judged = await _seen.judgedByHeader(listed);
        if (judged != null) {
          return _seen.entryWith(entry, await _seen.of(judged));
        }
      } else if (!_seen.needsHeader(settled)) {
        return _seen.entryWith(entry, await _seen.of(settled));
      } else {
        final seen = await _seen.seenInfoOf(listed);
        if (seen != null) return _seen.entryWith(entry, seen);
      }
    } on ObjectNotFoundError {
      // The object went between the listing and its header read: judged below
      // as a replacement, which head then answers.
    } on InvalidHeaderError {
      // The header is damaged, or a plain object replaced this one before its
      // header was read: head below tells which.
    } on StorageError catch (error, stack) {
      if (!isUnreadableInfo(error)) Error.throwWithStackTrace(error, stack);
      return _seen.entryWith(entry, null);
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
    } on StorageError catch (error, stack) {
      if (!isUnreadableInfo(error)) Error.throwWithStackTrace(error, stack);
      return _seen.entryWith(entry, null);
    }
  }
}
