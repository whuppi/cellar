import 'package:cellar/src/cellar/locked_backend.dart';
import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/contract/object_info.dart';
import 'package:cellar/src/contract/storage_backend.dart';
import 'package:cellar/src/rules/key_validation.dart';
import 'package:cellar/src/rules/metadata_validation.dart';
import 'package:cellar/src/rules/reserved_metadata.dart';
import 'package:cellar/src/rules/write_conditions.dart';

/// Changes the metadata of an object without losing a name cellar keeps.
final class ScopeMetadata {
  /// Made once by `StorageScope`, after the parts it works with.
  ScopeMetadata({
    required this._forCaller,
    required this.backendKey,
    required this._backend,
  });
  final Future<T> Function<T>(Future<T> Function() body) _forCaller;

  /// The key in the backend of a key of the scope.
  final String Function(String key) backendKey;
  final StorageBackend _backend;

  /// What `StorageScope.replaceMetadata` does.
  Future<void> replaceMetadata(
    String key, {
    String? contentType,
    Map<String, String> metadata = const {},
    String? ifMatch,
  }) {
    validateKey(key);
    validateMetadata(metadata);
    return _forCaller(
      () => _replaceKeepingCellarNames(
        backendKey(key),
        contentType: contentType,
        metadata: metadata,
        ifMatch: ifMatch,
      ),
    );
  }

  /// Replaces the metadata of the backend key [full] with [metadata] and the
  /// names cellar keeps in its stored record, which the caller never sees and
  /// a change of the caller's must not lose. The record is read first. With
  /// conditions the write is conditional on the etag read, and a change
  /// between the two starts over, in at most [_patchAttempts] attempts, and
  /// then it writes without a condition.
  Future<void> _replaceKeepingCellarNames(
    String full, {
    String? contentType,
    required Map<String, String> metadata,
    String? ifMatch,
  }) async {
    if (ifMatch != null || !_backend.capabilities.conditions) {
      final info = await _backend.head(full);
      return _backend.replaceMetadata(
        full,
        contentType: contentType,
        metadata: {...metadata, ...cellarNamesOf(info?.metadata ?? const {})},
        ifMatch: ifMatch,
      );
    }
    var kept = const <String, String>{};
    for (var attempt = 0; attempt < _patchAttempts; attempt++) {
      final info = await _backend.head(full);
      if (info == null) {
        return _backend.replaceMetadata(
          full,
          contentType: contentType,
          metadata: metadata,
        );
      }
      kept = cellarNamesOf(info.metadata);
      try {
        return await _backend.replaceMetadata(
          full,
          contentType: contentType,
          metadata: {...metadata, ...kept},
          ifMatch: info.etag,
        );
      } on PreconditionFailedError {
        continue;
      }
    }
    // Contention never refuses an unconditional metadata change: the last
    // attempt's names go with the write, as a plain change keeps the last one.
    return _backend.replaceMetadata(
      full,
      contentType: contentType,
      metadata: {...metadata, ...kept},
    );
  }

  /// How many attempts [patchMetadata] makes when another change of the object
  /// lands between its read and its write.
  static const int _patchAttempts = 16;

  /// What `StorageScope.patchMetadata` does.
  Future<void> patchMetadata(
    String key, {
    Map<String, String> set = const {},
    Iterable<String> remove =
        const {}, // words-ok: Map.remove names the entry a patch deletes
    String? ifMatch,
  }) async {
    validateKey(key);
    validateMetadata(set);
    final conditions = _backend.capabilities.conditions;
    if (ifMatch != null && !conditions) {
      throw conditionsMissing(key, LockedBackend.nameOf(_backend));
    }
    final full = backendKey(key);
    // The stored record, names cellar keeps included: they are not removable
    // by [remove] and so the change carries them.
    Future<ObjectInfo?> stored() => _forCaller(() => _backend.head(full));
    Future<void> change(ObjectInfo info, {required String? matching}) =>
        _forCaller(
          () => _backend.replaceMetadata(
            full,
            contentType: info.contentType,
            metadata: {
              for (final entry in info.metadata.entries)
                if (isCellarName(entry.key) || !remove.contains(entry.key))
                  entry.key: entry.value,
              ...set,
            },
            ifMatch: matching,
          ),
        );
    if (ifMatch != null) {
      final info = await stored();
      if (info == null || info.etag != ifMatch) {
        throw PreconditionFailedError(
          key,
          expected: ifMatch,
          actual: info?.etag,
        );
      }
      return change(info, matching: ifMatch);
    }
    if (!conditions) {
      final info = await stored();
      if (info == null) throw ObjectNotFoundError(key);
      return change(info, matching: null);
    }
    for (var attempt = 0; attempt < _patchAttempts; attempt++) {
      final info = await stored();
      if (info == null) throw ObjectNotFoundError(key);
      try {
        return await change(info, matching: info.etag);
      } on PreconditionFailedError {
        // Another change landed after the read: read the object again.
      }
    }
    throw WriteBusyError(
      key,
      cause: 'the object kept changing while its metadata was patched',
    );
  }
}
