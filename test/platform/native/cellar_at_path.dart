/// A cellar over the folder `path`, holding the form that replaces the removed
/// `Cellar.atPath` in the native tests: a [FileSystemBackend] per bucket under
/// `path/<bucket>`, and for an encrypted bucket an [EncryptedBackend] whose
/// `plaintextMaterializer` is `path/.cellar-plaintext/<bucket>`.
library;

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart';
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart'
    show fileSystemBackendWithSeams;
import 'package:cellar/src/backends/file_system/os/file_system_os.dart'
    show FileSystemOs;

/// A [Cellar] over the folders under `path`. Its [Cellar.dispose] also disposes
/// the backends it built, as `Cellar.atPath` did. With [os], each bucket's
/// backend makes its file calls through that port.
Cellar cellarAtPath(
  String path, {
  required String name,
  Map<String, BucketConfig>? buckets,
  String defaultBucket = defaultBucketName,
  String? keyPrefix,
  CellarEncryption? encryption,
  EvictionErrorCallback? onEvictionError,
  void Function(String message)? onNotice,
  FileSystemOs? os,
}) {
  final configs = buckets ?? {defaultBucket: const BucketConfig()};
  final backends = <String, StorageBackend>{};
  final lifecycles = <String, Lifecycle>{};
  final built = <StorageBackend>[];
  for (final entry in configs.entries) {
    final bucket = entry.key;
    final config = entry.value;
    final folder = '$path/$bucket';
    final StorageBackend raw = os == null
        ? FileSystemBackend(
            folder,
            excludeFromBackup: config.excludeFromBackup,
            durability: config.durability,
            checksum: config.checksum,
            verifyReads: config.verifyReads,
            onNotice: onNotice,
          )
        : fileSystemBackendWithSeams(
            folder,
            os: os,
            excludeFromBackup: config.excludeFromBackup,
            durability: config.durability,
            checksum: config.checksum,
            verifyReads: config.verifyReads,
            onNotice: onNotice,
          );
    built.add(raw);
    final lifecycle = config.lifecycle;
    if (lifecycle != null) lifecycles[bucket] = lifecycle;
    if (encryption != null) {
      final plaintext = FileSystemBackend(
        '$path/.cellar-plaintext/$bucket',
        excludeFromBackup: true,
        onNotice: onNotice,
      );
      built.add(plaintext);
      backends[bucket] = EncryptedBackend(
        inner: raw,
        encryptor: encryption.encryptor,
        keyResolver: encryption.keyResolver,
        encryptByDefault: encryption.encryptByDefault,
        plaintextMaterializer: plaintext,
      );
    } else {
      backends[bucket] = raw;
    }
  }
  return _PathCellar(
    backends,
    defaultBucket: defaultBucket,
    keyPrefix: keyPrefix,
    lifecycles: lifecycles,
    onEvictionError: onEvictionError,
    onNotice: onNotice,
    built: built,
  );
}

final class _PathCellar extends Cellar {
  _PathCellar(
    super.backends, {
    required super.defaultBucket,
    super.keyPrefix,
    super.lifecycles,
    super.onEvictionError,
    super.onNotice,
    required this.built,
  }) : super.withBackends();

  final List<StorageBackend> built;

  @override
  Future<void> dispose() async {
    try {
      await super.dispose();
    } finally {
      for (final backend in built) {
        try {
          await backend.dispose();
        } catch (_) {
          // The cellar's own dispose reports its failure.
        }
      }
    }
  }
}
