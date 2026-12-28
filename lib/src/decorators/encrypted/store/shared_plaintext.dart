import 'dart:async';

import 'package:cellar/src/contract/capabilities/object_materializer.dart';
import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/contract/materialized_object.dart';
import 'package:cellar/src/contract/object_info.dart';
import 'package:cellar/src/contract/storage_backend.dart';
import 'package:cellar/src/decorators/encrypted/store/encrypted_opening.dart';
import 'package:cellar/src/decorators/encrypted/store/encrypted_reads.dart';
import 'package:cellar/src/decorators/encrypted/store/seen_info.dart';

/// A decrypted handle one instance shares among the callers of one version of
/// an object. [handle] completes when the fill does; [holds] counts the
/// callers that hold it.
final class SharedPlaintext {
  /// The one whose fill gives [handle].
  SharedPlaintext(this.handle);

  /// The handle, once it is filled.
  final Future<MaterializedObject> handle;

  /// The callers that hold it.
  int holds = 0;
}

/// Hands out plaintext as files: one decrypted copy for every handle of the
/// same bytes.
final class PlaintextFiles {
  /// Made once by the backend, after the parts it works with.
  PlaintextFiles({
    required this._opening,
    required this._reads,
    required this._seen,
    required this.checkNotDisposed,
    required this._inner,
    required this._plaintextMaterializer,
  });
  final EncryptedOpening _opening;
  final EncryptedReads _reads;
  final SeenInfo _seen;

  /// Throws a [StateError] once the backend is disposed.
  final void Function() checkNotDisposed;
  final StorageBackend _inner;
  final ObjectMaterializer? _plaintextMaterializer;

  /// The decrypted handles this instance shares, by object key and etag: one
  /// per version that a caller holds. Its decrypt is this instance's alone.
  final Map<(String, String), SharedPlaintext> shared = {};

  /// How often a materialize starts over after the object changed under it.
  static const int _fillRounds = 3;

  /// What `materialize` of the materializer of `EncryptedBackend` does. The layer
  /// offers that materializer only over an inner backend that has one.
  Future<MaterializedObject> materialize(
    String key, {
    bool decrypt = true,
    bool privateCopy = false,
  }) async {
    checkNotDisposed();
    await _opening.ready(key);
    final innerMaterializer = _inner.capabilities.materializer!;
    // `decrypt: false` asks for the stored bytes, for a caller that decrypts
    // them itself or stores them elsewhere: they are handed out whatever the
    // record says of them.
    if (!decrypt) {
      if (await _inner.head(key) == null) throw ObjectNotFoundError(key);
      return innerMaterializer.materialize(
        key,
        decrypt: false,
        privateCopy: privateCopy,
      );
    }

    for (var round = 1; round <= _fillRounds; round++) {
      final seen = await _seen.look(key);
      if (seen == null) throw ObjectNotFoundError(key);
      final info = seen.judged;

      // A caller that joins a decrypted file reads nothing, so what a read asks
      // is asked here: a caller that may not read the object gets no handle.
      await _reads.askForKey(info);

      if (_seen.isSealed(info) || _seen.isOldEncrypted(info)) {
        // The plaintext is a handle the plaintext store makes (the inner
        // backend's, when there is none), so this layer stores no object and no
        // key of its own.
        //
        // A shared handle is one decrypt of one version, held by this
        // instance's callers; a `privateCopy` one is a copy the caller owns.
        // An object with no etag has no version to share by, so it is decrypted
        // on each call and never shared.
        if (!privateCopy && info.etag != null) {
          final shared = await _materializeShared(key, info);
          if (shared != null) return shared;
        }
        return materializeStream(_reads.readStream(key), key: key);
      }

      // The inner store hands out what it holds by then, which may be another
      // writer's encrypted bytes: the version is looked at again.
      final handle = await innerMaterializer.materialize(
        key,
        privateCopy: privateCopy,
      );
      final bool isStill;
      try {
        isStill = await _seen.isStill(seen.stored);
      } catch (error, stack) {
        await handle.dispose();
        Error.throwWithStackTrace(error, stack);
      }
      if (isStill) return handle;
      await handle.dispose();
    }
    throw ReadError(key, cause: 'the object kept being replaced');
  }

  /// What `materializeStream` of the materializer of `EncryptedBackend` does.
  Future<MaterializedObject> materializeStream(
    Stream<List<int>> stream, {
    required String key,
  }) async {
    checkNotDisposed();
    await _opening.ready(key);
    final store = _plaintextMaterializer ?? _inner.capabilities.materializer!;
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
      final ObjectInfo? after;
      try {
        after = await _inner.head(key);
      } catch (error, stack) {
        // The caller gets the error and no handle, so its hold ends here: the
        // decrypted copy goes with it.
        await handle.dispose();
        Error.throwWithStackTrace(error, stack);
      }
      if (after?.etag == seen.etag) return handle;
      await handle.dispose();
      // Another version is another object: its key is asked for as the first
      // one's was, since the caller may join a file that another one filled.
      final next = after == null ? null : await _seen.head(key);
      if (next == null) throw ObjectNotFoundError(key);
      await _reads.askForKey(next);
      if (next.etag == null) return null;
      seen = next;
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
    final joined = shared[id];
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
  SharedPlaintext _startShared((String, String) id, String key) {
    late final SharedPlaintext live;
    live = SharedPlaintext(
      materializeStream(_reads.readStream(key), key: key).onError<Object>((
        error,
        stack,
      ) {
        if (identical(shared[id], live)) shared.remove(id);
        Error.throwWithStackTrace(error, stack);
      }),
    );
    shared[id] = live;
    return live;
  }

  /// Takes one caller's hold off [live]. The last one removes the entry and
  /// disposes its handle.
  Future<void> _releaseShared((String, String) id, SharedPlaintext live) async {
    live.holds--;
    if (live.holds > 0) return;
    if (identical(shared[id], live)) shared.remove(id);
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
}
