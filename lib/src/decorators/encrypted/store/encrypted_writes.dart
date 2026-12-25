import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/src/contract/capabilities/object_mover.dart';
import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/contract/storage_backend.dart';
import 'package:cellar/src/contract/write_options.dart';
import 'package:cellar/src/decorators/encrypted/encryption_key_resolver.dart';
import 'package:cellar/src/decorators/encrypted/object_encryptor.dart';
import 'package:cellar/src/decorators/encrypted/store/encrypted_opening.dart';
import 'package:cellar/src/decorators/encrypted/store/encrypted_reads.dart';
import 'package:cellar/src/decorators/encrypted/store/seen_info.dart';
import 'package:cellar/src/decorators/encrypted/store/stream_cipher.dart';
import 'package:cellar/src/foundation/key_queue.dart';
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
    await _opening.refuseWrite();
    _seen.refuseOwnNames(key, options.metadata);
    final shouldEncrypt = options.encrypt ?? encryptByDefault;

    // Every change of a key waits for the one that holds it, so a write
    // never lands while a streamed write of the key fills.
    if (!shouldEncrypt) {
      return _queue.run(key, () => _inner.write(key, bytes, options));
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
    await _opening.refuseWrite();
    _seen.refuseOwnNames(key, options.metadata);
    final shouldEncrypt = options.encrypt ?? encryptByDefault;

    // The key is held until the caller's stream ends, so no other change of
    // the key lands while the stream fills.
    if (!shouldEncrypt) {
      return _queue.run(
        key,
        () => _inner.writeStream(key, byteStream, options),
      );
    }
    return _queue.run(key, () => _cipher.write(key, byteStream, options));
  }

  /// What `EncryptedBackend.delete` does.
  Future<void> delete(String key, {String? ifMatch}) async {
    checkNotDisposed();
    await _opening.refuseWrite();
    return _queue.run(key, () => _inner.delete(key, ifMatch: ifMatch));
  }

  /// What `EncryptedBackend.deletePrefix` does.
  Future<void> deletePrefix(String prefix) async {
    checkNotDisposed();
    await _opening.refuseWrite();
    return _inner.deletePrefix(prefix);
  }

  /// What `EncryptedBackend.copy` does.
  Future<void> copy(String sourceKey, String destKey) async {
    checkNotDisposed();
    _opening.refuseTempKey(destKey);
    await _opening.refuseWrite();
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
    final plainStream = _reads.readStream(sourceKey);
    await _cipher.write(
      destKey,
      plainStream,
      WriteOptions(
        encrypt: true,
        encryptionKey: destEncKey,
        contentType: info.contentType,
        metadata: _seen.withoutOwnNames(info.metadata),
      ),
    );
  }

  /// Moves the object the way [copy] decides to copy it, by the encryption
  /// keys the two keys resolve to: an object that is not encrypted, two
  /// locked keys and the same key on both sides are the inner backend's move
  /// ([inner]), since the ciphertext does not depend on the storage key;
  /// exactly one key throws `EncryptionKeyMissingError`, and two different
  /// keys re-encrypt the object into the destination, then delete the source.
  /// The inner moves keep the time the object was written; the re-encrypting
  /// move writes new bytes, so the destination takes a new time. It is the one
  /// move that does not keep it.
  Future<void> moveObject(
    String sourceKey,
    String destKey,
    ObjectMover inner,
  ) async {
    checkNotDisposed();
    _opening.refuseTempKey(destKey);
    await _opening.refuseWrite();
    return _queue.runAll([
      sourceKey,
      destKey,
    ], () => _moveHeld(sourceKey, destKey, inner));
  }

  /// [moveObject], for a caller that holds both keys.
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

  /// What `EncryptedBackend.replaceMetadata` does.
  Future<void> replaceMetadata(
    String key, {
    String? contentType,
    Map<String, String> metadata = const {},
    String? ifMatch,
  }) async {
    checkNotDisposed();
    await _opening.refuseWrite();
    _seen.refuseOwnNames(key, metadata);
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
        metadata: {...metadata, ...kept, ..._seen.copiedNames(info.metadata)},
        ifMatch: ifMatch,
      );
    });
  }
}
