/// A cellar over the folder `path`, holding the form that replaces the removed
/// `Cellar.atPath` in the native tests: a [FileSystemBackend] per bucket under
/// `path/<bucket>`, and for an encrypted bucket an [EncryptedBackend] whose
/// `plaintextStore` is `path/.cellar-plaintext/<bucket>`.
///
/// A cellar does not dispose the backends its caller built (ruling 10). The
/// helper builds them, so it records them, and [DisposeAtPath.disposeWithBackends]
/// disposes them with the cellar.
library;

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart';
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart'
    show fileSystemBackendWithSeams;
import 'package:cellar/src/backends/file_system/os/file_system_os.dart'
    show FileSystemOs;

/// The backends [cellarAtPath] built for each cellar it returned, outermost
/// first: an encryption wrapper, then the backend it wraps, then the plaintext
/// backend of its materializer.
final Expando<List<StorageBackend>> _built = Expando<List<StorageBackend>>(
  'cellarAtPath backends',
);

/// A [Cellar] over the folders under `path`. With [os], each bucket's backend
/// makes its file calls through that port.
Cellar cellarAtPath(
  String path, {
  required String name,
  Map<String, BucketConfig>? buckets,
  String defaultBucket = defaultBucketName,
  String? keyPrefix,
  CellarEncryption? encryption,
  void Function(LifecycleFailure failure)? onLifecycleError,
  void Function(StorageNotice notice)? onNotice,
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
    final lifecycle = config.lifecycle;
    if (lifecycle != null) lifecycles[bucket] = lifecycle;
    if (encryption != null && config.encryptionMode != EncryptionMode.none) {
      final plaintext = FileSystemBackend(
        '$path/.cellar-plaintext/$bucket',
        excludeFromBackup: true,
        onNotice: onNotice,
      );
      final wrapper = EncryptedBackend(
        inner: raw,
        bucket: bucket,
        encryption: encryption,
        mode: config.encryptionMode,
        plaintextStore: plaintext,
      );
      built.addAll([wrapper, raw, plaintext]);
      backends[bucket] = wrapper;
    } else {
      built.add(raw);
      backends[bucket] = raw;
    }
  }
  final cellar = Cellar.withBackends(
    backends,
    defaultBucket: defaultBucket,
    keyPrefix: keyPrefix,
    lifecycles: lifecycles,
    onLifecycleError: onLifecycleError,
    onNotice: onNotice,
  );
  _built[cellar] = built;
  return cellar;
}

extension DisposeAtPath on Cellar {
  /// Disposes this cellar, then every backend [cellarAtPath] built for it,
  /// outermost first. Each is disposed in its own `try`, and the first error is
  /// rethrown once all of them ran. Throws [StateError] for a cellar the helper
  /// did not build, so a wrong call fails loudly.
  Future<void> disposeWithBackends() async {
    final built = _built[this];
    if (built == null) {
      throw StateError(
        'disposeWithBackends: this cellar was not built by cellarAtPath',
      );
    }
    Object? firstError;
    StackTrace? firstStack;
    try {
      await dispose();
    } catch (error, stack) {
      firstError = error;
      firstStack = stack;
    }
    for (final backend in built) {
      try {
        await backend.dispose();
      } catch (error, stack) {
        firstError ??= error;
        firstStack ??= stack;
      }
    }
    if (firstError != null) {
      Error.throwWithStackTrace(firstError, firstStack!);
    }
  }
}
