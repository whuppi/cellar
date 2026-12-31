import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/contract/object_info.dart';
import 'package:cellar/src/contract/object_seal.dart';
import 'package:cellar/src/contract/storage_backend.dart';
import 'package:cellar/src/contract/write_options.dart';
import 'package:cellar/src/decorators/encrypted/sealed/overwrite.dart';
import 'package:cellar/src/decorators/encrypted/sealed/seal_constants.dart';
import 'package:cellar/src/decorators/encrypted/sealed/seal_frame.dart';
import 'package:cellar/src/decorators/encrypted/sealed/seal_grant.dart';
import 'package:cellar/src/decorators/encrypted/sealed/seal_header.dart';
import 'package:cellar/src/decorators/encrypted/sealed/seal_keys.dart';
import 'package:cellar/src/decorators/encrypted/sealed/seal_problem.dart';
import 'package:cellar/src/decorators/encrypted/sealed/seal_stream.dart';
import 'package:cellar/src/decorators/encrypted/sealed/seal_wrap.dart';
import 'package:cellar/src/decorators/encrypted/store/seal_sessions.dart';
import 'package:cellar/src/encryption/seal_cipher.dart';
import 'package:cellar/src/encryption/wrapping_keys.dart';
import 'package:cellar/src/foundation/callbacks.dart';
import 'package:cellar/src/foundation/growing_bytes.dart';
import 'package:cellar/src/rules/reserved_metadata.dart';

/// The record of a sealed object, with its seal entry parsed: what one read
/// hands on, so it parses the entry once.
typedef SealedRecord = ({ObjectInfo info, SealEntry entry});

/// The object a read began on is no sealed one any more: the caller judges
/// the key again. Never leaves the encryption layer.
final class NoLongerSealed implements Exception {
  /// The record that was found has no seal entry.
  const NoLongerSealed();
}

/// Writes and reads sealed objects over an inner backend: the seal format's
/// sections on writing, reading and refusals.
final class SealedObjects {
  /// The sealed objects of a store, as the bucket of the given name. New ones
  /// are sealed in `cipher`, in chunks of 2^`chunkExponent` bytes; those of
  /// [alsoReads] are opened too.
  SealedObjects({
    required this._inner,
    required this._bucket,
    required this._cipher,
    required this._wrappingKeys,
    required this._chunkExponent,
    List<SealCipher> alsoReads = const [],
  }) : _ciphers = {
         for (final cipher in alsoReads) cipher.id: cipher,
         _cipher.id: _cipher,
       };

  final StorageBackend _inner;
  final String _bucket;
  final SealCipher _cipher;
  final WrappingKeys _wrappingKeys;
  final int _chunkExponent;
  final Map<int, SealCipher> _ciphers;
  final SealSessions _sessions = SealSessions();

  /// How often a read starts over when the object changes under it: the first
  /// attempt and four more.
  static const int _attempts = 5;

  ObjectPlace _place(String key) => ObjectPlace(bucket: _bucket, key: key);

  /// Whether [inner]'s record has a seal entry. Throws when the record holds a
  /// name of the family that this build does not know.
  bool isSealed(ObjectInfo inner) => _entryOf(inner) != null;

  /// [inner] with its seal entry, or null when it has none. Throws as
  /// [isSealed] does.
  SealedRecord? recordOf(ObjectInfo inner) => switch (_entryOf(inner)) {
    final entry? => (info: inner, entry: entry),
    null => null,
  };

  /// What a caller sees of the sealed object [inner]: the size by the frame,
  /// and the metadata without cellar's names. Asks for no key and reads no
  /// byte; the size is the store's claim.
  ObjectInfo describe(ObjectInfo inner) {
    final entry = _required(inner);
    final frame = _frameOf(inner, entry);
    return inner.copyWith(
      size: frame.plaintextLength,
      encrypted: true,
      seal: sealOf(entry),
      metadata: {
        for (final MapEntry(:key, :value) in inner.metadata.entries)
          if (!isLaterCellarName(key)) key: value,
      },
    );
  }

  /// Seals [plaintext] into the object at [key], as one commit of the inner
  /// backend. Asks the application for the current wrapping key first; without
  /// one nothing is stored.
  Future<void> write(
    String key,
    Stream<List<int>> plaintext,
    WriteOptions options,
  ) async {
    final wrappingKey = await _wrappingKeys.current(_place(key));
    if (wrappingKey == null) throw EncryptionKeyMissingError(key);
    final random = Random.secure();
    final dataKey = _randomBytes(random, sealKeyLength);
    final salt = _randomBytes(random, sealSaltLength);
    final head8 = sealHead8(
      cipherId: _cipher.id,
      chunkExponent: _chunkExponent,
    );
    final prk = sealPrk(dataKey, salt);
    final chunkKeyBytes = sealChunkKeyBytes(prk, head8);
    try {
      final header = SealHeader(
        cipherId: _cipher.id,
        chunkExponent: _chunkExponent,
        salt: salt,
        commitment: sealCommitment(prk, head8),
      );
      final grant = await sealDataKey(
        cipher: _cipher,
        wrappingKeyBytes: wrappingKey.keyBytes,
        wrappingKeyId: wrappingKey.id,
        dataKey: dataKey,
        header: header,
        place: _place(key),
        random: random,
      );
      // Not first in `finally`: the body may take hours to come.
      overwrite(dataKey);
      overwrite(prk);
      final chunkKey = await _cipher.importKey(chunkKeyBytes);
      overwrite(chunkKeyBytes);
      try {
        await _inner.writeStream(
          key,
          sealStream(
            _counted(key, plaintext, options),
            cipher: _cipher,
            chunkKey: chunkKey,
            chunkExponent: _chunkExponent,
          ),
          WriteOptions(
            contentType: options.contentType,
            metadata: {
              ...options.metadata,
              metaSeal: SealEntry(header: header, grant: grant).encode(),
            },
            ifAbsent: options.ifAbsent,
            ifMatch: options.ifMatch,
            agedFrom: options.agedFrom,
          ),
        );
      } finally {
        chunkKey.dispose();
      }
    } finally {
      overwrite(dataKey);
      overwrite(prk);
      overwrite(chunkKeyBytes);
    }
  }

  /// [plaintext], its progress told in plaintext bytes, refused above the
  /// format's limit.
  Stream<List<int>> _counted(
    String key,
    Stream<List<int>> plaintext,
    WriteOptions options,
  ) {
    var bytes = 0;
    return plaintext.map((event) {
      if (event.length > sealMaxPlaintext - bytes) {
        throw WriteError(key, cause: 'a plaintext above 2^48 bytes');
      }
      bytes += event.length;
      tell(() => options.onProgress?.call(bytes, null));
      return event;
    });
  }

  /// The plaintext of the object at [key], after its end is proven. [known] is
  /// the inner record when the caller has just read it.
  Future<Uint8List> read(String key, {SealedRecord? known}) => _startingOver(
    key,
    known,
    (record) => _withSeal(key, record, (seal) async {
      final body = seal.openWhole(_bodyOf(key, seal));
      final answer = GrowingBytes(seal.frame.plaintextLength);
      // The chunk of a small object is the answer itself, once the end is proven.
      Uint8List? only;
      try {
        await for (final chunk in body) {
          if (seal.frame.chunkCount == 1) {
            only = chunk;
            continue;
          }
          try {
            await answer.add(chunk);
          } finally {
            overwrite(chunk);
          }
        }
        if (only case final chunk?) {
          only = null;
          return chunk;
        }
        return await answer.take();
      } finally {
        await overwriteInTurns([?only, ...answer.held]);
      }
    }),
  );

  /// The plaintext of the object at [key], each chunk once it has opened. It
  /// starts over when the object changes before the first byte is handed out,
  /// and never after it.
  Stream<List<int>> readStream(String key, {SealedRecord? known}) async* {
    var record = known ?? _sealedRecord(await _head(key));
    for (var attempt = 1; ; attempt++) {
      var released = false;
      final seal = await _openFor(key, record);
      try {
        await for (final chunk in seal.openWhole(_bodyOf(key, seal))) {
          released = true;
          yield chunk;
        }
        return;
      } on Exception catch (failure, stack) {
        if (!_isBodyFailure(failure)) {
          Error.throwWithStackTrace(failure, stack);
        }
        final changed = await _changed(key, record.info, failure, stack);
        if (released || attempt == _attempts) {
          throw ReadError(key, cause: 'the object changed while it was read');
        }
        record = _sealedRecord(changed);
      } finally {
        seal.dispose();
      }
    }
  }

  /// The stored body of the object at [key], which [seal] opens. A body of one
  /// chunk is one read, since the first plaintext waits for all of it either
  /// way, and a store answers one read sooner than a stream. The read asks for
  /// one byte more than the record tells, so a longer body is refused as the
  /// stream of it is, and a much longer one is never held.
  Stream<List<int>> _bodyOf(String key, OpenSeal seal) =>
      seal.frame.chunkCount > 1
      ? _inner.readStream(key)
      : Stream.fromFuture(
          _inner.readRange(key, start: 0, length: seal.frame.storedLength + 1),
        );

  /// The plaintext of the object at [key] from [start], at most [length] bytes.
  Future<Uint8List> readRange(
    String key, {
    required int start,
    required int length,
    SealedRecord? known,
  }) => _startingOver(
    key,
    known,
    (record) => _withSeal(
      key,
      record,
      (seal) => seal.readRange(start: start, length: length),
    ),
  );

  /// Opens the wrapped data key of the object at [key] that [inner] describes,
  /// over its [stored] bytes; [proveLength] opens its end too. The caller
  /// disposes it.
  Future<OpenSeal> open(
    String key,
    ObjectInfo inner,
    StoredBytes stored, {
    bool proveLength = false,
  }) => _open(key, _sealedRecord(inner), stored, proveLength: proveLength);

  Future<OpenSeal> _open(
    String key,
    SealedRecord record,
    StoredBytes stored, {
    bool proveLength = false,
  }) async {
    final (info: inner, :entry) = record;
    final frame = _frameOf(inner, entry);
    final dataKey = await _dataKeyOf(key, entry);
    final prk = sealPrk(dataKey, entry.header.salt);
    overwrite(dataKey);
    final cipher = _ciphers[entry.header.cipherId]!;
    final head8 = entry.header.head8;
    final keys = <CipherKey>[];
    try {
      for (var run = 0; run <= entry.runs.length; run++) {
        final bytes = run == 0
            ? sealChunkKeyBytes(prk, head8)
            : sealChunkKeyBytes(
                prk,
                head8,
                run: run,
                runSalt: entry.runs[run - 1].salt,
              );
        try {
          keys.add(await cipher.importKey(bytes));
        } finally {
          overwrite(bytes);
        }
      }
      final seal = OpenSeal(
        key: key,
        entry: entry,
        frame: frame,
        etag: inner.etag,
        cipher: cipher,
        chunkKeys: keys,
        stored: stored,
      );
      if (proveLength) {
        try {
          await seal.proveLength();
        } on Exception catch (failure, stack) {
          Error.throwWithStackTrace(sealErrorOf(key, failure), stack);
        }
      }
      return seal;
    } catch (error, stack) {
      for (final chunkKey in keys) {
        chunkKey.dispose();
      }
      Error.throwWithStackTrace(error, stack);
    } finally {
      overwrite(prk);
    }
  }

  /// The value of the seal entry for the same body at [destKey]: [seal]'s data
  /// key, unwrapped again and sealed under the wrapping key the application
  /// answers for that place.
  ///
  /// Null when [destKey] is another place whose wrapping key is another key
  /// than the one that opened the source, whatever their ids say: the holder of
  /// the source's key can know the data key, so the caller seals the content
  /// anew. At the object's own place this is the change of its wrapping key.
  Future<String?> entryFor(OpenSeal seal, String destKey) async {
    final wrappingKey = await _wrappingKeys.current(_place(destKey));
    if (wrappingKey == null) throw EncryptionKeyMissingError(destKey);
    final entry = seal.entry;
    final opener = await _wrappingKeyOf(seal.key, entry);
    if (destKey != seal.key &&
        !sealDigestsEqual(wrappingKey.keyBytes, opener.keyBytes)) {
      return null;
    }
    final dataKey = await _dataKeyUnder(opener, seal.key, entry);
    try {
      final grant = await sealDataKey(
        cipher: _cipher,
        wrappingKeyBytes: wrappingKey.keyBytes,
        wrappingKeyId: wrappingKey.id,
        dataKey: dataKey,
        header: entry.header,
        place: _place(destKey),
        runs: entry.runs,
        random: Random.secure(),
      );
      return SealEntry(
        header: entry.header,
        grant: grant,
        runs: entry.runs,
      ).encode();
    } finally {
      overwrite(dataKey);
    }
  }

  /// Asks the application for the wrapping key of the sealed object [inner],
  /// as every read does. Throws when there is none.
  Future<void> askForKey(ObjectInfo inner) =>
      _wrappingKeyOf(inner.key, _required(inner));

  /// Forgets every opened seal, and keeps none that a read still opens.
  void dispose() => _sessions.close();

  Future<ObjectInfo> _head(String key) async =>
      await _inner.head(key) ?? (throw ObjectNotFoundError(key));

  SealEntry? _entryOf(ObjectInfo inner) {
    final SealEntry? entry;
    try {
      entry = SealEntry.of(inner.metadata);
    } on SealProblem catch (problem, stack) {
      Error.throwWithStackTrace(sealErrorOf(inner.key, problem), stack);
    }
    if (entry == null) return null;
    for (final id in [entry.header.cipherId, entry.grant.cipherId]) {
      if (!_ciphers.containsKey(id)) {
        throw UnsupportedEncryptionError(
          inner.key,
          reason: UnsupportedEncryptionReason.cipherNotGiven,
          found: id,
        );
      }
    }
    return entry;
  }

  SealEntry _required(ObjectInfo inner) =>
      _entryOf(inner) ?? (throw const NoLongerSealed());

  SealedRecord _sealedRecord(ObjectInfo inner) =>
      (info: inner, entry: _required(inner));

  SealFrame _frameOf(ObjectInfo inner, SealEntry entry) {
    final frame = sealFrame(
      storedLength: inner.size,
      chunkExponent: entry.header.chunkExponent,
    );
    if (frame == null) {
      throw CorruptedObjectError(
        inner.key,
        cause: 'no sealed object is ${inner.size} bytes long',
      );
    }
    if (entry.runs.isNotEmpty && entry.runs.last.start > frame.chunkCount) {
      throw CorruptedObjectError(
        inner.key,
        cause: 'a run starts after the last chunk',
      );
    }
    return frame;
  }

  /// The wrapping key that [entry]'s data key is sealed under, for the object
  /// at [key]. With no answer every kept seal that this wrapping key opened is
  /// forgotten: an application that locks a profile answers for none of its
  /// objects, and only one of them is asked for here.
  Future<WrappingKey> _wrappingKeyOf(String key, SealEntry entry) async {
    final id = entry.grant.wrappingKeyId;
    final wrappingKey = await _wrappingKeys.withId(id, _place(key));
    if (wrappingKey != null) return wrappingKey;
    _sessions.dropOpenedBy(id);
    throw EncryptionKeyMissingError(key);
  }

  /// The data key of the object at [key]; the caller overwrites it.
  Future<Uint8List> _dataKeyOf(String key, SealEntry entry) async =>
      _dataKeyUnder(await _wrappingKeyOf(key, entry), key, entry);

  Future<Uint8List> _dataKeyUnder(
    WrappingKey wrappingKey,
    String key,
    SealEntry entry,
  ) async {
    try {
      return await openDataKey(
        cipher: _ciphers[entry.grant.cipherId]!,
        wrappingKeyBytes: wrappingKey.keyBytes,
        grant: entry.grant,
        header: entry.header,
        place: _place(key),
        runs: entry.runs,
      );
    } on Exception catch (failure, stack) {
      if (failure is! SealAuthenticationError &&
          failure is! SealCommitmentFailure) {
        Error.throwWithStackTrace(failure, stack);
      }
      Error.throwWithStackTrace(EncryptionKeyRejectedError(key), stack);
    }
  }

  Future<OpenSeal> _openFor(String key, SealedRecord record) => _open(
    key,
    record,
    (offset, length) => _inner.readRange(key, start: offset, length: length),
  );

  /// [body] over the seal of [record]'s version, kept for the next read when the
  /// version has an etag. The application is asked for the wrapping key at
  /// every call, also when the seal is kept.
  Future<T> _withSeal<T>(
    String key,
    SealedRecord record,
    Future<T> Function(OpenSeal seal) body,
  ) async {
    final (:info, :entry) = record;
    final etag = info.etag;
    if (etag == null) {
      final seal = await _openFor(key, record);
      try {
        return await body(seal);
      } finally {
        seal.dispose();
      }
    }
    _frameOf(info, entry);
    final id = (
      key: key,
      etag: etag,
      length: info.size,
      entry: info.metadata[metaSeal]!,
      wrappingKeyId: entry.grant.wrappingKeyId,
    );
    await _wrappingKeyOf(key, entry);
    return _sessions.use(id, () => _openFor(key, record), body);
  }

  /// [attempt] on the record of [key], again with the new one when the body did
  /// not open and the object has changed.
  Future<T> _startingOver<T>(
    String key,
    SealedRecord? known,
    Future<T> Function(SealedRecord record) attempt,
  ) async {
    var record = known ?? _sealedRecord(await _head(key));
    for (var i = 1; i <= _attempts; i++) {
      try {
        return await attempt(record);
      } on Exception catch (failure, stack) {
        if (!_isBodyFailure(failure)) {
          Error.throwWithStackTrace(failure, stack);
        }
        record = _sealedRecord(
          await _changed(key, record.info, failure, stack),
        );
      }
    }
    throw ReadError(key, cause: 'the object kept being replaced');
  }

  bool _isBodyFailure(Object failure) =>
      failure is SealChunkFailure || failure is SealEndFailure;

  /// The record of [key] when it is not the one of [read] any more. Throws the
  /// error of [failure] when the seal entry and the length are the same.
  Future<ObjectInfo> _changed(
    String key,
    ObjectInfo read,
    Object failure,
    StackTrace stack,
  ) async {
    final now = await _head(key);
    if (now.size == read.size &&
        now.metadata[metaSeal] == read.metadata[metaSeal]) {
      Error.throwWithStackTrace(sealErrorOf(key, failure), stack);
    }
    return now;
  }
}

/// What a caller is told of the seal entry [entry]. All of it is in the clear.
ObjectSeal sealOf(SealEntry entry) => ObjectSeal(
  id: [
    for (final byte in sealIdOf(entry.header.commitment, entry.runsBytes))
      byte.toRadixString(16).padLeft(2, '0'),
  ].join(),
  wrappingKeyId: entry.grant.wrappingKeyId,
  cipherId: entry.header.cipherId,
  wrappingCipherId: entry.grant.cipherId,
  chunkSize: entry.header.chunkSize,
);

/// The error a caller sees for [failure], what the codec threw about the object
/// at [key]: the table of the format's section on reading.
Object sealErrorOf(String key, Object failure) {
  switch (failure) {
    case SealProblem(:final kind, :final found):
      return switch (kind) {
        SealProblemKind.notASeal || SealProblemKind.badChunkExponent =>
          InvalidHeaderError(key, cause: failure),
        SealProblemKind.unknownSuite => UnsupportedEncryptionError(
          key,
          reason: UnsupportedEncryptionReason.cipherNotGiven,
          found: found,
        ),
        SealProblemKind.badEntry => CorruptedObjectError(key, cause: failure),
        SealProblemKind.laterVersion ||
        SealProblemKind.unknownFlags ||
        SealProblemKind.laterEntry ||
        SealProblemKind.laterGrant ||
        SealProblemKind.laterFamilyName => UnsupportedEncryptionError(
          key,
          reason: UnsupportedEncryptionReason.laterFormat,
          found: found,
        ),
      };
    case SealChunkFailure(:final index):
      return ChunkVerificationError(key, index);
    case SealEndFailure():
      return CorruptedObjectError(key, cause: 'the object does not end here');
    default:
      return failure;
  }
}

Uint8List _randomBytes(Random random, int length) {
  final bytes = Uint8List(length);
  for (var i = 0; i < length; i++) {
    bytes[i] = random.nextInt(256);
  }
  return bytes;
}
