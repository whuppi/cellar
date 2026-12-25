import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/src/contract/capabilities/object_mover.dart';
import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/contract/object_info.dart';
import 'package:cellar/src/contract/storage_backend.dart';
import 'package:cellar/src/contract/write_options.dart';
import 'package:cellar/src/decorators/encrypted/encryption_key_resolver.dart';
import 'package:cellar/src/decorators/encrypted/object_encryptor.dart';
import 'package:cellar/src/decorators/encrypted/store/encrypted_opening.dart';
import 'package:cellar/src/decorators/encrypted/store/encrypted_reads.dart';
import 'package:cellar/src/decorators/encrypted/store/seen_info.dart';
import 'package:cellar/src/decorators/encrypted/store/stream_cipher.dart';
import 'package:cellar/src/foundation/key_queue.dart';
import 'package:cellar/src/format/specs/encryption/format_1_0.dart'
    show encryptedName1_0;
import 'package:cellar/src/rules/key_validation.dart' show encryptedStateKey;
import 'package:cellar/src/rules/reserved_metadata.dart';

/// Writes, copies, moves and changes objects.
final class EncryptedWrites {
  /// Made once by the backend, after the parts it works with.
  EncryptedWrites({
    required this._cipher,
    required this._opening,
    required this._reads,
    required this._seen,
    required this.checkNotDisposed,
    required this.encryptByDefault,
    required this._queue,
    required this._inner,
    required this._encryptor,
    required this._keyResolver,
  });
  final StreamCipher _cipher;
  final EncryptedOpening _opening;
  final EncryptedReads _reads;
  final SeenInfo _seen;

  /// Throws a [StateError] once the backend is disposed.
  final void Function() checkNotDisposed;

  /// Whether an object is encrypted when its write does not say.
  final bool encryptByDefault;
  final KeyQueue _queue;
  final StorageBackend _inner;
  final ObjectEncryptor _encryptor;
  final EncryptionKeyResolver? _keyResolver;

  /// What `EncryptedBackend.write` does.
  Future<void> write(
    String key,
    Uint8List bytes, [
    WriteOptions options = const WriteOptions(),
  ]) async {
    checkNotDisposed();
    _opening.refuseTempKey(key);
    await _opening.refuseWrite(key);
    _seen.refuseOwnNames(key, options.metadata);
    final shouldEncrypt = options.encrypt ?? encryptByDefault;

    // A write waits for the change that holds the key. A streamed write holds
    // no key while it fills, so this write may land before it commits.
    if (!shouldEncrypt) {
      return _queue.run(
        key,
        () => _inner.write(key, bytes, _plainOptions(options)),
      );
    }

    final encKey = await _cipher.resolveKey(key, options);
    final encrypted = await _encryptor.encryptBytes(bytes, encKey);

    final encOptions = WriteOptions(
      contentType: options.contentType,
      metadata: {
        ...options.metadata,
        ..._seen.ownNames({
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

  /// What `EncryptedBackend.writeStream` does.
  Future<void> writeStream(
    String key,
    Stream<List<int>> byteStream, [
    WriteOptions options = const WriteOptions(),
  ]) async {
    checkNotDisposed();
    _opening.refuseTempKey(key);
    await _opening.refuseWrite(key);
    _seen.refuseOwnNames(key, options.metadata);
    final shouldEncrypt = options.encrypt ?? encryptByDefault;

    // No hold on the key: the inner backend commits once, when the stream
    // ends, and the last commit wins as on every plain backend.
    if (!shouldEncrypt) {
      return _inner.writeStream(key, byteStream, _plainOptions(options));
    }
    return _cipher.write(key, byteStream, options);
  }

  /// [options] for a plain write. A caller's bare `encrypted` gets the marker
  /// that says the object is not encrypted, so no store reads it as an old
  /// encrypted object.
  WriteOptions _plainOptions(WriteOptions options) {
    if (!options.metadata.containsKey(encryptedName1_0)) return options;
    return WriteOptions(
      encrypt: options.encrypt,
      encryptionKey: options.encryptionKey,
      contentType: options.contentType,
      metadata: {...options.metadata, metaEncrypted: 'false'},
      onProgress: options.onProgress,
      ifAbsent: options.ifAbsent,
      ifMatch: options.ifMatch,
      agedFrom: options.agedFrom,
    );
  }

  /// What `EncryptedBackend.delete` does.
  Future<void> delete(String key, {String? ifMatch}) async {
    checkNotDisposed();
    await _opening.refuseWrite(key);
    return _queue.run(key, () => _inner.delete(key, ifMatch: ifMatch));
  }

  /// What `EncryptedBackend.deletePrefix` does.
  Future<void> deletePrefix(String prefix) async {
    checkNotDisposed();
    await _opening.refuseWrite(prefix);
    // A delete that covers the layer's mark is a clear of the store as far as
    // the mark goes: the mark is owed with the facts it had, and written before
    // the delete returns, or the delete throws.
    if (!encryptedStateKey.startsWith(prefix)) {
      return _inner.deletePrefix(prefix);
    }
    await _opening.oweAsStored(prefix);
    await _inner.deletePrefix(prefix);
    await _opening.ensureMark(prefix);
  }

  /// What `EncryptedBackend.copy` does.
  Future<void> copy(String sourceKey, String destKey) async {
    checkNotDisposed();
    _opening.refuseTempKey(destKey);
    await _opening.refuseWrite(destKey);
    await _queue.run(destKey, () => _copy(sourceKey, destKey));
  }

  /// [copy], for a caller that holds [destKey]. Answers the etag the
  /// source had before it was copied, or null on a backend that keeps none: a
  /// move deletes the source only while it still has it. With
  /// [ageToKeep] a re-encrypted destination gets the age stamp it answers for
  /// the source, as a move does; a copy is a new object and carries none.
  Future<String?> _copy(
    String sourceKey,
    String destKey, {
    DateTime? Function(ObjectInfo source)? ageToKeep,
  }) async {
    final info = await _seen.head(sourceKey);
    if (info == null) throw ObjectNotFoundError(sourceKey);

    if (!_seen.isEncrypted(info)) {
      // Not encrypted — simple copy, unless the record says otherwise: the copy
      // would carry it, and be a whole record then.
      if (info is UnboundObjectInfo && !info.recordStands) {
        return _copyPlain(
          sourceKey,
          destKey,
          info,
          agedFrom: ageToKeep?.call(info),
        );
      }
      await _inner.copy(sourceKey, destKey);
      return info.etag;
    }

    // Encrypted — re-encrypt with the destination key
    // This ensures cross-profile copies work correctly
    final sourceEncKey = await _keyResolver?.resolveKey(sourceKey);
    final destEncKey = await _keyResolver?.resolveKey(destKey);

    if (sourceEncKey == null || destEncKey == null) {
      // A byte copy here could stamp the destination with ciphertext its own
      // key can't decrypt (MAC failures later, far from the cause), and while
      // a side does not resolve nothing says whether the two keys are one.
      throw EncryptionKeyMissingError(
        sourceEncKey == null ? sourceKey : destKey,
      );
    }

    // Read-decrypt source → write-encrypt dest, carrying the caller's
    // metadata across. A source that moves while it is read is read again, so
    // the destination is one version of the source, never a mix.
    var current = info;
    for (var attempt = 1; ; attempt++) {
      try {
        await _reencrypt(
          sourceKey,
          destKey,
          current,
          destEncKey,
          agedFrom: ageToKeep?.call(current),
        );
        return current.etag;
      } on _SourceMoved {
        if (attempt >= _copyAttempts) {
          throw WriteError(
            destKey,
            cause: 'the source kept changing while it was copied',
          );
        }
        current =
            await _seen.head(sourceKey) ??
            (throw ObjectNotFoundError(sourceKey));
      }
    }
  }

  /// How many times a re-encrypting copy starts over when its source changes.
  static const int _copyAttempts = 3;

  /// One re-encrypting copy of the object [info] describes. Its last piece is
  /// followed by a check that the source still has [info]'s etag; the commit
  /// comes after the check, so a moved source commits nothing.
  Future<void> _reencrypt(
    String sourceKey,
    String destKey,
    ObjectInfo info,
    Object destEncKey, {
    required DateTime? agedFrom,
  }) {
    return _cipher.write(
      destKey,
      _whileUnchanged(sourceKey, info),
      WriteOptions(
        encrypt: true,
        encryptionKey: destEncKey,
        contentType: info.contentType,
        metadata: _seen.withoutOwnNames(info.metadata),
        agedFrom: agedFrom,
      ),
    );
  }

  /// The content of the object [info] describes. The last piece is followed by
  /// a check that the source still has [info]'s etag.
  Stream<List<int>> _whileUnchanged(String sourceKey, ObjectInfo info) async* {
    yield* _reads.readStream(sourceKey);
    final etag = info.etag;
    if (etag != null && (await _inner.head(sourceKey))?.etag != etag) {
      throw const _SourceMoved();
    }
  }

  /// A copy of the plain object [info] describes, whose stored record says it is
  /// encrypted: the destination gets the caller's names alone. Answers the etag
  /// of the source.
  Future<String?> _copyPlain(
    String sourceKey,
    String destKey,
    ObjectInfo info, {
    required DateTime? agedFrom,
  }) async {
    try {
      await _inner.writeStream(
        destKey,
        _whileUnchanged(sourceKey, info),
        WriteOptions(
          contentType: info.contentType,
          metadata: {
            ..._seen.withoutOwnNames(info.metadata),
            if (info.metadata[metaEncrypted] case final marker?)
              metaEncrypted: marker,
          },
          agedFrom: agedFrom,
        ),
      );
    } on _SourceMoved {
      throw WriteError(
        destKey,
        cause: 'the source changed while it was copied',
      );
    }
    return info.etag;
  }

  /// Moves the object the way [copy] decides to copy it, by the encryption
  /// keys the two keys resolve to: an object that is not encrypted and the
  /// same key on both sides are the inner backend's move ([inner]), since the
  /// ciphertext does not depend on the storage key; a key that does not resolve
  /// on either side throws `EncryptionKeyMissingError`, and two different
  /// keys re-encrypt the object into the destination, then delete the source.
  /// The inner moves keep the time the object was written; the re-encrypting
  /// move writes new bytes, so the destination takes a new `lastModified`. It
  /// is the one move that does not keep that date. Every move keeps the
  /// object's age: the re-encrypted object gets the stamp [ageToKeep] answers
  /// for the source, which is its own stamp or, for an object with none in a
  /// cellar with no `trustedNow`, the date it was written.
  Future<void> moveObject(
    String sourceKey,
    String destKey,
    ObjectMover inner,
    DateTime? Function(ObjectInfo source) ageToKeep,
  ) async {
    checkNotDisposed();
    _opening.refuseTempKey(destKey);
    await _opening.refuseWrite(destKey);
    return _queue.runAll([
      sourceKey,
      destKey,
    ], () => _moveHeld(sourceKey, destKey, inner, ageToKeep));
  }

  /// [moveObject], for a caller that holds both keys.
  Future<void> _moveHeld(
    String sourceKey,
    String destKey,
    ObjectMover inner,
    DateTime? Function(ObjectInfo source) ageToKeep,
  ) async {
    final info = await _seen.head(sourceKey);
    if (info == null) throw ObjectNotFoundError(sourceKey);
    // The inner move carries the stored record, and the destination's is then
    // one of its body: a record the bytes prove wrong must not become one.
    final recordStands = info is! UnboundObjectInfo || info.recordStands;
    if (!_seen.isEncrypted(info)) {
      if (recordStands) return inner.move(sourceKey, destKey);
      return _moveByCopy(sourceKey, destKey, ageToKeep);
    }
    final sourceEncKey = await _keyResolver?.resolveKey(sourceKey);
    final destEncKey = await _keyResolver?.resolveKey(destKey);
    if (sourceEncKey == null || destEncKey == null) {
      throw EncryptionKeyMissingError(
        sourceEncKey == null ? sourceKey : destKey,
      );
    }
    if (recordStands &&
        (identical(sourceEncKey, destEncKey) || sourceEncKey == destEncKey)) {
      return inner.move(sourceKey, destKey);
    }
    return _moveByCopy(sourceKey, destKey, ageToKeep);
  }

  /// A move that writes new bytes. The source goes only if it is still the
  /// version that was copied: a write that landed on it meanwhile is kept, and
  /// the move ends with the conflict.
  Future<void> _moveByCopy(
    String sourceKey,
    String destKey,
    DateTime? Function(ObjectInfo source) ageToKeep,
  ) async {
    final copied = await _copy(sourceKey, destKey, ageToKeep: ageToKeep);
    await _inner.delete(
      sourceKey,
      ifMatch: _inner.capabilities.conditions ? copied : null,
    );
  }

  /// What `EncryptedBackend.replaceMetadata` does.
  Future<void> replaceMetadata(
    String key, {
    String? contentType,
    Map<String, String> metadata = const {},
    String? ifMatch,
  }) async {
    checkNotDisposed();
    await _opening.refuseWrite(key);
    _seen.refuseOwnNames(key, metadata);
    // Preserve the internal encryption names. metadata is REPLACED, not
    // merged, so passing only user metadata would strip
    // [encryptedMetadataNames] — leaving readStream, readRange, and head
    // unable to tell the object is encrypted, handing back ciphertext as
    // plaintext. The head and the update are one step of the key's queue.
    // The names cellar keeps that a caller does not see (a later build's) are
    // carried from the stored record too, encrypted or not.
    return _queue.run(key, () async {
      // Without a caller's condition, the head's etag is the condition: a
      // replace of an object another writer changed in between names the
      // encryption names of the object it saw, so it is tried again.
      for (var attempt = 1; ; attempt++) {
        final info = await _seen.head(key);
        final kept = {
          for (final entry
              in (info?.metadata ?? const <String, String>{}).entries)
            if (isLaterCellarName(entry.key)) entry.key: entry.value,
        };
        // An encrypted object keeps the layer's names; a plain one whose
        // caller says the bare `encrypted` gets the marker that says it is not
        // encrypted, so no store reads it as an old encrypted object.
        final names = {
          ...metadata,
          ...kept,
          if (info != null && _seen.isEncrypted(info))
            ..._seen.layerNames(info.metadata)
          else if (metadata.containsKey(encryptedName1_0))
            metaEncrypted: 'false',
        };
        final condition =
            ifMatch ?? (_inner.capabilities.conditions ? info?.etag : null);
        try {
          return await _inner.replaceMetadata(
            key,
            contentType: contentType,
            metadata: names,
            ifMatch: condition,
          );
        } on PreconditionFailedError catch (error, stack) {
          if (ifMatch != null || attempt >= 3) {
            Error.throwWithStackTrace(error, stack);
          }
        }
      }
    });
  }
}

/// The source of a re-encrypting copy changed while it was read.
final class _SourceMoved implements Exception {
  const _SourceMoved();
}
