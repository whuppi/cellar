import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/src/contract/capabilities/object_mover.dart';
import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/contract/object_info.dart';
import 'package:cellar/src/contract/storage_backend.dart';
import 'package:cellar/src/contract/write_options.dart';
import 'package:cellar/src/decorators/encrypted/store/encrypted_opening.dart';
import 'package:cellar/src/decorators/encrypted/store/sealed_objects.dart';
import 'package:cellar/src/decorators/encrypted/store/sealed_transfers.dart';
import 'package:cellar/src/decorators/encrypted/store/seen_info.dart';
import 'package:cellar/src/encryption/encryption_mode.dart';
import 'package:cellar/src/foundation/key_queue.dart';
import 'package:cellar/src/rules/key_validation.dart'
    show encryptedStateKey, isStateKey;

/// Writes, copies, moves and changes objects.
final class EncryptedWrites {
  /// Made once by the backend, after the parts it works with.
  EncryptedWrites({
    required this._sealed,
    required this._transfers,
    required this._opening,
    required this._seen,
    required this.checkNotDisposed,
    required this._mode,
    required this._queue,
    required this._inner,
  });
  final SealedObjects _sealed;
  final SealedTransfers _transfers;
  final EncryptedOpening _opening;
  final SeenInfo _seen;

  /// Throws a [StateError] once the backend is disposed.
  final void Function() checkNotDisposed;
  final EncryptionMode _mode;
  final KeyQueue _queue;
  final StorageBackend _inner;

  /// Whether a write of [key] with [options] is sealed. Throws for one that
  /// asks for plain in a bucket that holds encrypted objects only. Cellar's
  /// own records are plain in every mode: the lifecycle saves them when no key
  /// is there to ask for.
  bool _seals(String key, WriteOptions options) {
    if (isStateKey(key)) return false;
    if (_mode == EncryptionMode.required && options.encrypt == false) {
      throw ArgumentError.value(
        false,
        'encrypt',
        'this bucket holds encrypted objects only (EncryptionMode.required)',
      );
    }
    return options.encrypt ?? _mode != EncryptionMode.onRequest;
  }

  /// What `EncryptedBackend.write` does.
  Future<void> write(
    String key,
    Uint8List bytes, [
    WriteOptions options = const WriteOptions(),
  ]) async {
    checkNotDisposed();
    final seals = _seals(key, options);
    _opening.refuseTempKey(key);
    await _opening.refuseWrite(key);
    _seen.refuseOwnNames(key, options.metadata);
    // A write waits for the change that holds the key. A streamed write holds
    // no key while it fills, so this write may land before it commits.
    return _queue.run(
      key,
      () => seals
          ? _sealed.write(key, Stream.value(bytes), _quiet(options))
          : _inner.write(key, bytes, _plainOptions(options)),
    );
  }

  /// [options] with no progress: a buffered write reports none.
  WriteOptions _quiet(WriteOptions options) => WriteOptions(
    contentType: options.contentType,
    metadata: options.metadata,
    ifAbsent: options.ifAbsent,
    ifMatch: options.ifMatch,
    agedFrom: options.agedFrom,
  );

  /// What `EncryptedBackend.writeStream` does.
  Future<void> writeStream(
    String key,
    Stream<List<int>> byteStream, [
    WriteOptions options = const WriteOptions(),
  ]) async {
    checkNotDisposed();
    final seals = _seals(key, options);
    _opening.refuseTempKey(key);
    await _opening.refuseWrite(key);
    _seen.refuseOwnNames(key, options.metadata);
    // No hold on the key: the inner backend commits once, when the stream
    // ends, and the last commit wins as on every plain backend.
    return seals
        ? _sealed.write(key, byteStream, options)
        : _inner.writeStream(key, byteStream, _plainOptions(options));
  }

  /// [options] for a plain write. A caller's bare `encrypted` gets the marker
  /// that says the object is not encrypted, so no store reads it as an old
  /// encrypted object.
  WriteOptions _plainOptions(WriteOptions options) {
    final mark = _seen.plainMark(null, options.metadata);
    if (mark.isEmpty) return options;
    return WriteOptions(
      encrypt: options.encrypt,
      contentType: options.contentType,
      metadata: {...options.metadata, ...mark},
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
    // The source too: whether it is encrypted decides how it is copied, so no
    // buffered write may change it in between.
    await _queue.runAll([
      sourceKey,
      destKey,
    ], () => _transfers.copy(sourceKey, destKey));
  }

  /// Moves the object at [sourceKey] to [destKey] with [inner], the inner
  /// backend's mover. The object keeps its age, and the time it was written
  /// where it is not written again: see [SealedTransfers.move].
  Future<void> moveObject(
    String sourceKey,
    String destKey,
    ObjectMover inner,
    DateTime? Function(ObjectInfo source) ageToKeep,
  ) async {
    checkNotDisposed();
    _opening.refuseTempKey(destKey);
    // By the name of the key, before any encryption key is asked for: a
    // resolver may answer another object at each call, and two keys that
    // differ encrypt the object again and then delete the source.
    if (sourceKey == destKey) {
      await _opening.ready(sourceKey);
      if (await _inner.exists(sourceKey)) return;
      throw ObjectNotFoundError(sourceKey);
    }
    await _opening.refuseWrite(destKey);
    return _queue.runAll([
      sourceKey,
      destKey,
    ], () => _transfers.move(sourceKey, destKey, inner, ageToKeep));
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
    // The head and the update are one step of the key's queue.
    return _queue.run(
      key,
      () => _transfers.replaceMetadata(
        key,
        contentType: contentType,
        metadata: metadata,
        ifMatch: ifMatch,
      ),
    );
  }
}
