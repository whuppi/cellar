import 'dart:async';

import 'package:cellar/src/cellar/bucket_config.dart';
import 'package:cellar/src/cellar/cellar_origin.dart';
import 'package:cellar/src/cellar/default_backend/default_backend.dart';
import 'package:cellar/src/cellar/lifecycle/lifecycle.dart';
import 'package:cellar/src/cellar/storage_roots.dart';
import 'package:cellar/src/contract/durability.dart';
import 'package:cellar/src/contract/storage_notice.dart';
import 'package:cellar/src/decorators/encrypted/encrypted_backend.dart';
import 'package:cellar/src/decorators/forwarding/forwarding_backend.dart';
import 'package:cellar/src/encryption/encryption_mode.dart';
import 'package:cellar/src/foundation/callbacks.dart';
import 'package:cellar/src/contract/storage_backend.dart';

/// Checks the buckets an app asks for and builds the backend of each.
final class CellarAssembly {
  /// Made once by `Cellar`, after the parts it works with.
  CellarAssembly({
    required this._origin,
    required this.name,
    required this._roots,
    required this.onNotice,
    required this.heldStoreWait,
    required this._providedBackends,
  });
  final CellarOrigin _origin;

  /// The name of the cellar, null for one over given backends.
  final String? name;
  final StorageRoots? _roots;

  /// Hears what the app should know and no operation fails for.
  final void Function(StorageNotice notice)? onNotice;

  /// How long an open waits for a store another build holds.
  final Duration? heldStoreWait;
  final Map<String, StorageBackend>? _providedBackends;

  /// Throws [ArgumentError] when [lifecycle] asks for a size rule it has no
  /// limit for: the checks a `const` [Lifecycle] makes as asserts, kept in
  /// release builds.
  static void checkLifecycle(String bucket, Lifecycle? lifecycle) {
    if (lifecycle == null) return;
    final maxBytes = lifecycle.maxBytes;
    final evictTo = lifecycle.evictTo;
    if (lifecycle.enforceOnWrite && maxBytes == null) {
      throw ArgumentError.value(
        bucket,
        'bucket',
        'has enforceOnWrite without a maxBytes',
      );
    }
    if (evictTo == null) return;
    if (maxBytes == null) {
      throw ArgumentError.value(
        bucket,
        'bucket',
        'has evictTo without a maxBytes',
      );
    }
    if (evictTo < 0 || evictTo > maxBytes) {
      throw ArgumentError.value(
        evictTo,
        'evictTo',
        'of bucket "$bucket" must lie between 0 and maxBytes ($maxBytes)',
      );
    }
  }

  /// Build the raw (pre-encryption) backend for a bucket, dispatched
  /// on origin: platform-default or caller-supplied.
  Future<StorageBackend> buildRawBackend({
    required String bucket,
    required bool purgeable,
    required bool excludeFromBackup,
    required Durability durability,
    required bool checksum,
    required bool verifyReads,
  }) async {
    switch (_origin) {
      case CellarOrigin.platform:
        return initBackendForBucket(
          // Non-null by construction: the platform origin's constructor
          // requires a name.
          name: name!,
          bucket: bucket,
          purgeable: purgeable,
          excludeFromBackup: excludeFromBackup,
          durability: durability,
          checksum: checksum,
          verifyReads: verifyReads,
          roots: _roots,
          onNotice: _noticesOf(bucket),
          heldStoreWait: heldStoreWait,
        );
      case CellarOrigin.withBackends:
        return _providedBackends![bucket]!;
    }
  }

  /// Build the store an encrypted bucket decrypts into for `materialize`,
  /// outside the bucket: under the purgeable root for the platform origin.
  /// Null for `Cellar.withBackends`, where the caller builds the encryption
  /// layer's cache, and where the platform has no such store.
  Future<StorageBackend?> buildPlaintextBackend(String bucket) {
    final String root;
    switch (_origin) {
      case CellarOrigin.platform:
        final roots = _roots;
        if (roots == null) return Future.value();
        root = '${roots.purgeable}/$name';
      case CellarOrigin.withBackends:
        return Future.value();
    }
    return initPlaintextBackend(
      root: root,
      bucket: bucket,
      onNotice: _noticesOf(bucket),
    );
  }

  /// [onNotice] for the backend of [bucket], which does not know that name.
  void Function(StorageNotice notice)? _noticesOf(String bucket) {
    final onNotice = this.onNotice;
    if (onNotice == null) return null;
    return (notice) =>
        tell(() => onNotice(StorageNotice(notice.message, bucket: bucket)));
  }

  /// The buckets the app asked for, checked, with the default one among them.
  static Map<String, BucketConfig> resolveBuckets(
    Map<String, BucketConfig>? buckets,
    String defaultBucket,
  ) {
    if (buckets == null) {
      validateBucketName(defaultBucket);
      return {defaultBucket: const BucketConfig()};
    }
    if (buckets.isEmpty) {
      throw ArgumentError('buckets map must not be empty');
    }
    buckets.keys.forEach(validateBucketName);
    if (!buckets.containsKey(defaultBucket)) {
      throw ArgumentError.value(
        defaultBucket,
        'defaultBucket',
        'must be one of: ${buckets.keys.join(", ")}',
      );
    }
    return buckets;
  }

  /// The given backends, checked: names, the default bucket among them, and an
  /// encryption layer of the caller's own bound to its bucket's name, and to
  /// no second layer when the cellar [encrypts] too.
  static Map<String, StorageBackend> validateBackends(
    Map<String, StorageBackend> backends,
    String defaultBucket, {
    required bool encrypts,
  }) {
    if (backends.isEmpty) {
      throw ArgumentError('backends map must not be empty');
    }
    backends.keys.forEach(validateBucketName);
    if (!backends.containsKey(defaultBucket)) {
      throw ArgumentError.value(
        defaultBucket,
        'defaultBucket',
        'must be one of: ${backends.keys.join(", ")}',
      );
    }
    for (final MapEntry(key: name, value: backend) in backends.entries) {
      final layer = _encryptionLayerIn(backend);
      if (layer == null) continue;
      if (encrypts) {
        throw ArgumentError.value(
          name,
          'encryption',
          'the backend of this bucket is an EncryptedBackend already, and a '
              'second layer would seal each object twice',
        );
      }
      if (layer.bucket != name) {
        throw ArgumentError.value(
          name,
          'backends',
          'its EncryptedBackend was built for the bucket "${layer.bucket}": '
              'the name is part of every object it seals, so both must agree',
        );
      }
    }
    return backends;
  }

  /// The encryption layer in [backend], seen through [ForwardingBackend]s.
  static EncryptedBackend? _encryptionLayerIn(StorageBackend backend) =>
      switch (backend) {
        final EncryptedBackend layer => layer,
        ForwardingBackend(:final inner) => _encryptionLayerIn(inner),
        _ => null,
      };

  /// The configuration of each given backend's bucket.
  static Map<String, BucketConfig> bucketConfigsFor(
    Map<String, StorageBackend> backends,
    Map<String, Lifecycle>? lifecycles,
    Map<String, EncryptionMode>? encryptionModes,
  ) {
    for (final name in encryptionModes?.keys ?? const <String>[]) {
      if (backends.containsKey(name)) continue;
      throw ArgumentError.value(
        name,
        'encryptionModes',
        'must be one of: ${backends.keys.join(", ")}',
      );
    }
    final out = <String, BucketConfig>{};
    for (final name in backends.keys) {
      out[name] = BucketConfig(
        lifecycle: lifecycles?[name],
        encryptionMode: encryptionModes?[name] ?? EncryptionMode.required,
      );
    }
    return out;
  }
}
