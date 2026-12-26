import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/contract/list_page.dart';
import 'package:cellar/src/contract/object_info.dart';
import 'package:cellar/src/contract/storage_backend.dart';
import 'package:cellar/src/decorators/encrypted/cellar_encryption.dart';
import 'package:cellar/src/decorators/encrypted/store/encrypted_opening.dart';
import 'package:cellar/src/decorators/encrypted/store/sealed_objects.dart';
import 'package:cellar/src/decorators/encrypted/store/seen_info.dart';
import 'package:cellar/src/decorators/encrypted/store/stream_cipher.dart';
import 'package:cellar/src/rules/key_validation.dart' show isStateKey;

/// A range read that returned fewer bytes than the object it was made on
/// holds there: the object changed under it. Never leaves `EncryptedBackend`.
final class _ShortRange implements Exception {
  const _ShortRange();
}

/// Reads and lists objects in plaintext: a sealed one through [SealedObjects],
/// one of the encryptor format through the application's encryptor, an
/// unencrypted one as it is where the bucket's mode allows it.
///
/// Cellar's own records are read as they are stored, in every mode: they are
/// plain, and no key that a scope takes can name one.
final class EncryptedReads {
  /// Made once by the backend, after the parts it works with.
  EncryptedReads({
    required this._sealed,
    required this._encryptorFormat,
    required this._opening,
    required this._seen,
    required this.checkNotDisposed,
    required this._inner,
  }) : _oldStreams = _encryptorFormat == null
           ? null
           : StreamCipher(_encryptorFormat);
  final SealedObjects _sealed;
  final EncryptorFormat? _encryptorFormat;
  final StreamCipher? _oldStreams;
  final EncryptedOpening _opening;
  final SeenInfo _seen;

  /// Throws a [StateError] once the backend is disposed.
  final void Function() checkNotDisposed;
  final StorageBackend _inner;

  /// How many times a read starts over when its object is replaced under it:
  /// the first attempt and three more.
  static const int _attempts = 4;

  static Never _keptChanging(String key) =>
      throw ReadError(key, cause: 'the object kept being replaced');

  Future<ObjectInfo> _headOf(String key) async =>
      await _inner.head(key) ?? (throw ObjectNotFoundError(key));

  /// Whether [after] is still the version [before] describes. The identity of
  /// a version is its etag. A time and a size only stand in for it on a backend
  /// that keeps no etags.
  static bool _isSame(ObjectInfo before, ObjectInfo? after) =>
      after != null &&
      (before.etag != null && after.etag != null
          ? after.etag == before.etag
          : after.size == before.size &&
                after.lastModified == before.lastModified);

  /// What `EncryptedBackend.read` does.
  Future<Uint8List> read(String key) async {
    checkNotDisposed();
    await _opening.ready(key);
    if (isStateKey(key)) return _inner.read(key);
    for (var attempt = 1; attempt <= _attempts; attempt++) {
      final info = await _headOf(key);
      if (_sealed.recordOf(info) case final record?) {
        try {
          return await _sealed.read(key, known: record);
        } on NoLongerSealed {
          continue;
        }
      }
      final sized = _seen.judgedBySizes(info);
      if (sized != null) _seen.refuseUnreadable(sized);
      final raw = await _inner.read(key);
      // A sealed body carries no mark of its own, so only the record tells
      // whether these bytes are the ones it described.
      if (!_isSame(info, await _inner.head(key))) continue;
      final judged = sized ?? _seen.judged(info, raw);
      if (_isPlain(judged, raw)) {
        _refusePlain(judged);
        return raw;
      }
      _seen.refuseUnreadable(judged);
      return _decryptWhole(key, judged, raw);
    }
    _keptChanging(key);
  }

  /// Whether the object [judged], whose body begins with [first], is plain: by
  /// its record, or because a bare claim stands over bytes with no header.
  /// Throws when any other record says encrypted over such bytes.
  bool _isPlain(ObjectInfo judged, Uint8List first) {
    if (!_seen.isOldEncrypted(judged)) return true;
    final reader = _encryptorFormat;
    if (reader == null || reader.encryptor.isEncrypted(first)) return false;
    if (_seen.claims(judged)) return true;
    throw CorruptedObjectError(
      judged.key,
      cause: 'the record says encrypted, and the bytes have no header',
    );
  }

  /// Refuses the unencrypted object [info] where only encrypted ones are read.
  void _refusePlain(ObjectInfo info) =>
      _seen.refuseUnreadable(_seen.asPlain(info));

  /// The plaintext of [raw], the whole body of [info], an object of the
  /// encryptor format.
  Future<Uint8List> _decryptWhole(
    String key,
    ObjectInfo info,
    Uint8List raw,
  ) async {
    final encryptor = _encryptorFormat!.encryptor;
    final encKey = await _encryptorFormat.keyResolver.resolveKey(key);
    if (encKey == null) throw EncryptionKeyMissingError(key);
    if (raw.length < encryptor.headerSize) {
      throw CorruptedObjectError(key, cause: cutToHeader);
    }
    final size = _seen.geometryIn(info, _headerOf(raw)).originalSize;
    final Uint8List plaintext;
    // A streamed write left a header with no size: such a body is cut into
    // chunks as a stream is.
    if (encryptor.parseHeader(raw).originalSize > 0) {
      plaintext = await encryptor.decryptBytes(raw, encKey);
    } else {
      final builder = BytesBuilder(copy: false);
      await _oldStream(key, info, Stream.value(raw)).forEach(builder.add);
      plaintext = builder.takeBytes();
    }
    if (plaintext.length != size) {
      throw _otherLength(key, size, plaintext.length);
    }
    return plaintext;
  }

  /// [body] of [info], an object of the encryptor format, decrypted.
  Stream<List<int>> _oldStream(
    String key,
    ObjectInfo info,
    Stream<List<int>> body,
  ) => _oldStreams!.decrypting(
    key,
    body,
    recorded: true,
    namesEmpty: _seen.namesEmpty(info),
  );

  Uint8List _headerOf(Uint8List first) =>
      Uint8List.sublistView(first, 0, _encryptorFormat!.encryptor.headerSize);

  CorruptedObjectError _otherLength(String key, int size, int read) =>
      CorruptedObjectError(
        key,
        cause: 'the object holds $size bytes, and the read gave $read',
      );

  /// What `EncryptedBackend.readStream` does.
  Stream<List<int>> readStream(String key) =>
      _readStreamWhenReady(key, _opening.forStream(key));

  Stream<List<int>> _readStreamWhenReady(
    String key,
    Future<void>? ready,
  ) async* {
    checkNotDisposed();
    if (ready != null) await ready;
    if (isStateKey(key)) {
      yield* _inner.readStream(key);
      return;
    }
    for (var attempt = 1; attempt <= _attempts; attempt++) {
      final info = await _headOf(key);
      if (_sealed.recordOf(info) case final record?) {
        try {
          // Not `yield*`: what this stream throws before its first byte may
          // start the read over.
          await for (final chunk in _sealed.readStream(key, known: record)) {
            yield chunk;
          }
          return;
        } on NoLongerSealed {
          continue;
        }
      }
      final sized = _seen.judgedBySizes(info);
      if (sized != null) _seen.refuseUnreadable(sized);
      final pieces = StreamIterator<List<int>>(_inner.readStream(key));
      try {
        // The first bytes are held until the record is known to be theirs, so
        // nothing reaches the listener that a restart would take back.
        final wanted = _encryptorFormat?.encryptor.headerSize ?? 1;
        final held = BytesBuilder(copy: false);
        while (held.length < wanted && await pieces.moveNext()) {
          held.add(pieces.current);
        }
        if (!_isSame(info, await _inner.head(key))) continue;
        final first = held.takeBytes();
        final judged = sized ?? _seen.judged(info, first);
        final body = _from(first, pieces);
        if (_isPlain(judged, first)) {
          _refusePlain(judged);
          yield* body;
          return;
        }
        _seen.refuseUnreadable(judged);
        final size = first.length < wanted
            ? null
            : _seen.geometryIn(judged, _headerOf(first)).originalSize;
        var length = 0;
        await for (final chunk in _oldStream(key, judged, body)) {
          length += chunk.length;
          yield chunk;
        }
        if (size == null || length == size) return;
        // The first bytes were this version's, so another length is never the
        // end of the object, whatever the key holds by now.
        if (_isSame(info, await _inner.head(key))) {
          throw _otherLength(key, size, length);
        }
        throw ReadError(key, cause: 'the object changed while it was read');
      } finally {
        await pieces.cancel();
      }
    }
    _keptChanging(key);
  }

  static Stream<List<int>> _from(
    Uint8List first,
    StreamIterator<List<int>> rest,
  ) async* {
    if (first.isNotEmpty) yield first;
    while (await rest.moveNext()) {
      yield rest.current;
    }
  }

  /// What `EncryptedBackend.readRange` does.
  Future<Uint8List> readRange(
    String key, {
    required int start,
    required int length,
  }) async {
    checkNotDisposed();
    // Chunks are found from [start], so one below 0 would name bytes that no
    // chunk holds.
    RangeError.checkNotNegative(start, 'start');
    await _opening.ready(key);
    if (isStateKey(key)) {
      return _inner.readRange(key, start: start, length: length);
    }
    Object? earlier;
    for (var attempt = 1; attempt <= _attempts; attempt++) {
      final info = await _headOf(key);
      if (_sealed.recordOf(info) case final record?) {
        try {
          return await _sealed.readRange(
            key,
            start: start,
            length: length,
            known: record,
          );
        } on NoLongerSealed {
          continue;
        }
      }
      Uint8List? result;
      Object? failure;
      StackTrace? failureStack;
      try {
        final judged =
            _seen.judgedBySizes(info) ?? await _seen.judgedByHeader(info);
        if (judged == null) continue;
        _seen.refuseUnreadable(judged);
        result = await _readRangeOnce(key, judged, start, length);
      } on Object catch (error, stack) {
        if (!_mayBeAChange(error)) Error.throwWithStackTrace(error, stack);
        failure = error;
        failureStack = stack;
      }
      if (!_isSame(info, await _inner.head(key))) continue;
      if (failure == null) return result!;
      if (earlier != null && earlier.runtimeType == failure.runtimeType) {
        Error.throwWithStackTrace(failure, failureStack!);
      }
      earlier = failure;
    }
    _keptChanging(key);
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

  /// One attempt of [readRange] on [info], an object that is not sealed.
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

    if (!_seen.isOldEncrypted(info)) return plainRange();

    final encryptor = _encryptorFormat!.encryptor;
    final encKey = await _encryptorFormat.keyResolver.resolveKey(key);
    if (encKey == null) throw EncryptionKeyMissingError(key);
    final header = await _inner.readRange(
      key,
      start: 0,
      length: encryptor.headerSize,
    );
    if (_isPlain(info, header)) {
      _refusePlain(info);
      return plainRange();
    }
    if (header.length < encryptor.headerSize) {
      throw CorruptedObjectError(key, cause: cutToHeader);
    }

    final g = await _seen.geometry(key, info);
    Future<Uint8List> chunk(int i) async {
      final isLastChunk = i == g.chunkCount - 1;
      final dataSize = isLastChunk
          ? g.originalSize - (i * g.chunkSize)
          : g.chunkSize;
      final stored = await _inner.readRange(
        key,
        start: g.headerSize + (i * (g.chunkSize + encryptor.chunkMacSize)),
        length: dataSize + encryptor.chunkMacSize,
      );
      return encryptor.decryptChunk(
        stored,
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
    final firstChunk = start ~/ g.chunkSize;
    final lastChunk = (start + length - 1) ~/ g.chunkSize;
    final buffer = BytesBuilder(copy: false);
    for (var i = firstChunk; i <= lastChunk && i < g.chunkCount; i++) {
      buffer.add(await chunk(i));
    }

    // The end is clamped, so a request past the end returns the available
    // bytes, as every other backend does.
    final from = start - firstChunk * g.chunkSize;
    final plaintext = buffer.takeBytes();
    final end = (from + length).clamp(0, plaintext.length);
    final slice = Uint8List.sublistView(plaintext, from, end);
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

  /// Asks the application for the key that opens [info], as every read does,
  /// for a caller that is given plaintext decrypted before. Throws when there
  /// is none.
  Future<void> askForKey(ObjectInfo info) async {
    if (_seen.isSealed(info)) return _sealed.askForKey(info);
    _seen.refuseUnreadable(info);
    if (!_seen.isOldEncrypted(info)) return;
    if (await _encryptorFormat!.keyResolver.resolveKey(info.key) == null) {
      throw EncryptionKeyMissingError(info.key);
    }
  }

  /// What `EncryptedBackend.head` does.
  Future<ObjectInfo?> head(String key) async {
    checkNotDisposed();
    await _opening.ready(key);
    if (isStateKey(key)) return _inner.head(key);
    for (var attempt = 1; attempt <= _attempts; attempt++) {
      final before = await _seen.head(key, ask: false);
      if (before == null) return null;
      if (!_seen.needsHeader(before)) return _seen.of(before);
      final seen = await _seen.seenInfoOf(before);
      if (seen != null) return seen;
    }
    _keptChanging(key);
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
  /// the version its information describes: the plaintext size of an object of
  /// the encryptor format whose metadata names none comes from a header read
  /// pinned to the listed etag ([SeenInfo.seenInfoOf]). When the key holds
  /// another version by then, the whole entry is rebuilt from [head], and
  /// dropped when the key is gone.
  /// An object that [head] refuses is listed with a null info.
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
      // The header is damaged, or an unencrypted object replaced this one
      // before its header was read: head below tells which.
    } on StorageError catch (error, stack) {
      if (!isUnreadableInfo(error)) {
        Error.throwWithStackTrace(error, stack);
      }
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
      if (!isUnreadableInfo(error)) {
        Error.throwWithStackTrace(error, stack);
      }
      return _seen.entryWith(entry, null);
    }
  }
}
