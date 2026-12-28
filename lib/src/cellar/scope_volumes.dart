import 'package:cellar/src/cellar/locked_backend.dart';
import 'package:cellar/src/cellar/scope_errors.dart';
import 'package:cellar/src/cellar/storage_scope.dart';
import 'package:cellar/src/contract/capabilities/volume_host.dart';
import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/contract/volume.dart';
import 'package:cellar/src/rules/key_validation.dart';

/// The volumes of a scope, for the facade alone: what `Cellar.volumes` calls.
/// Every key is the scope's own, and an error names it as the caller wrote it.
extension ScopeVolumes on StorageScope {
  /// Throws the refusal of a volume when this scope's bucket is under the
  /// cache root. Nothing is checked on the substrate first.
  void refuseVolume() {
    final bucket = purgeableBucket;
    if (bucket == null) return;
    throw ArgumentError.value(
      bucket,
      'bucket',
      'is under the cache root, where the system may delete files one at a '
          'time; a volume needs a bucket outside it',
    );
  }

  VolumeHost _volumeHost({String? key}) {
    final host = backend.capabilities.volumes;
    if (host == null) {
      throw CapabilityMissingError(
        key: key,
        capability: 'volumes',
        backend: LockedBackend.nameOf(backend),
        needed: 'a volume needs a substrate an engine can open in place',
      );
    }
    return host;
  }

  /// Creates the volume at the scoped key when there is none and answers it;
  /// nothing is done when it exists. Its `key` is
  /// scope-relative again, like every other result this scope hands back.
  Future<Volume> volumeCreate(String key, VolumeForm? form) async {
    validateKey(key);
    refuseVolume();
    final check = checkCreatable(key);
    if (check != null) await check;
    final host = _volumeHost(key: key);
    final volume = await _forCaller(
      () => host.create(backendKey(key), form: form),
    );
    return switch (volume) {
      VolumeDirectory(path: final native) => VolumeDirectory(
        key: key,
        path: native,
      ),
      VolumeIndexedDb(:final databaseName) => VolumeIndexedDb(
        key: key,
        databaseName: databaseName,
      ),
      VolumeOpfsDirectory(:final path) => VolumeOpfsDirectory(
        key: key,
        path: path,
      ),
      _ => throw StateError(
        'a ${volume.runtimeType} cannot be given the key of its scope',
      ),
    };
  }

  /// The forms this store can host for the scope's bucket.
  Future<Set<VolumeForm>> volumeForms() async {
    final host = _volumeHost();
    return _forCaller(() => host.forms());
  }

  /// The scoped keys that have a volume and begin with [prefix], sorted.
  Future<List<String>> volumeKeys(String prefix) async {
    validatePrefix(prefix);
    final host = _volumeHost();
    final found = await _forCaller(() => host.keys(backendPrefix(prefix)));
    final scoped = keyPrefix == null ? '' : '$keyPrefix/';
    return [
      for (final candidate in found)
        if (candidate.startsWith(scoped)) candidate.substring(scoped.length),
    ];
  }

  /// The bytes the volume at the scoped key holds; null when it has none.
  Future<int?> volumeSize(String key) async {
    validateKey(key);
    final host = _volumeHost(key: key);
    return _forCaller(() => host.size(backendKey(key)));
  }

  /// Deletes the volume at the scoped key; none is not an error.
  Future<void> volumeDelete(String key) async {
    validateKey(key);
    final host = _volumeHost(key: key);
    await _forCaller(() => host.delete(backendKey(key)));
  }

  /// Copies the volume at [fromKey] to [toKey] in [dest], a scope on a
  /// host of the same substrate.
  Future<void> copyVolumeToScope(
    String fromKey,
    StorageScope dest,
    String toKey,
  ) async {
    validateKey(fromKey);
    validateKey(toKey);
    dest.refuseVolume();
    final check = dest.checkCreatable(toKey);
    if (check != null) await check;
    final sourceHost = _volumeHost(key: fromKey);
    final destHost = dest._volumeHost(key: toKey);
    await _forCaller(
      () => sourceHost.copyTo(
        backendKey(fromKey),
        destHost,
        dest.backendKey(toKey),
      ),
      known: {backendKey(fromKey): fromKey, dest.backendKey(toKey): toKey},
      owner: dest,
    );
  }

  /// Moves the volume at [fromKey] to [toKey] in [dest], as
  /// [copyVolumeToScope] says.
  Future<void> moveVolumeToScope(
    String fromKey,
    StorageScope dest,
    String toKey,
  ) async {
    validateKey(fromKey);
    validateKey(toKey);
    dest.refuseVolume();
    final check = dest.checkCreatable(toKey);
    if (check != null) await check;
    final sourceHost = _volumeHost(key: fromKey);
    final destHost = dest._volumeHost(key: toKey);
    await _forCaller(
      () => sourceHost.moveTo(
        backendKey(fromKey),
        destHost,
        dest.backendKey(toKey),
      ),
      known: {backendKey(fromKey): fromKey, dest.backendKey(toKey): toKey},
      owner: dest,
    );
  }

  /// Deletes every volume whose scoped key begins with [prefix]. A volume
  /// that refuses does not stop the rest: the others are removed, and then one
  /// [VolumeInUseError] names those that stayed. A backend that hosts no
  /// volumes has none to delete.
  Future<void> deleteVolumesUnder(
    String prefix, {
    bool Function()? stopped,
  }) async {
    if (backend.capabilities.volumes == null) return;
    final refused = <String>[];
    for (final key in await volumeKeys(prefix)) {
      if (stopped?.call() ?? false) return;
      try {
        await volumeDelete(key);
      } on VolumeInUseError catch (error) {
        refused.addAll(error.keys);
      }
    }
    if (refused.isNotEmpty) throw VolumeInUseError(refused);
  }

  /// Runs [call], a call to the backend, so that an error it throws names the
  /// caller's keys. With no prefix on either scope there is nothing to map
  /// and [call] runs as it is.
  Future<T> _forCaller<T>(
    Future<T> Function() call, {
    Map<String, String> known = const {},
    StorageScope? owner,
  }) {
    final prefix = (owner ?? this).keyPrefix;
    if (keyPrefix == null && prefix == null) return call();
    return ScopeErrors.map(call, known, prefix);
  }
}
