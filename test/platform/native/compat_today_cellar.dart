// vm-only: today's cellar over a release's store folder, as the migration guide
// opens a 1.0.0 folder after upgrading. Shared by the cross-version battery and the
// committed fixtures battery.
library;

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart';

import '../../../tool/compat/api_2/compat_part_store.dart';
import '../../../tool/compat/api_2/encryptor.dart';
import '../../../tool/compat/api_2/part_folder.dart';
import '../../../tool/compat/core/test_encryptor.dart';
import '../../harness/test_encryption.dart';
import '../../harness/fake_encryptor.dart';

/// Puts the records and parts of [_store] back into the folder [_dir] on its
/// dispose, after the backend over it is disposed.
final class _SavePartFolder extends ForwardingBackend {
  _SavePartFolder(super.inner, this._store, this._dir);

  final CompatPartStore _store;
  final String _dir;

  @override
  Future<void> dispose() async => savePartFolder(_store, _dir);
}

/// Today's cellar over the release's folder under [stack], and every backend
/// the caller constructed for it, outermost first. A decorator never disposes what
/// it wraps, so the caller disposes each one in this list.
(Cellar, List<StorageBackend>) todayCellar(String stack, String folder) {
  final bucket = '$folder/default';
  switch (stack) {
    case 'plain':
      final backend = FileSystemBackend(bucket);
      return (
        Cellar.withBackends({'default': backend}, defaultBucket: 'default'),
        [backend],
      );
    // `chunked64` opens with today's default configuration, not the 64-byte chunk
    // the release wrote: the chunk size must be read from the store.
    case 'chunked':
    case 'chunked64':
      final oldStore = FileSystemBackend(bucket);
      final current = FileSystemBackend(bucket);
      final backend = ChunkedBackendUpgrade(
        oldStore: oldStore,
        current: current,
      );
      return (
        Cellar.withBackends({'default': backend}, defaultBucket: 'default'),
        [backend, oldStore, current],
      );
    // The chunk layer under encryption: today's encryption over the chunk upgrade,
    // which opens the release's chunk records with the default chunk size.
    case 'chunkedEncrypted':
      final oldStore = FileSystemBackend(bucket);
      final current = FileSystemBackend(bucket);
      final backend = ChunkedBackendUpgrade(
        oldStore: oldStore,
        current: current,
      );
      return (
        Cellar.withBackends(
          {'default': backend},
          defaultBucket: 'default',
          encryption: testEncryption(
            legacy: LegacyEncryption(
              encryptor: const TestObjectEncryptorV2(),
              keyResolver: const FixedKeyResolver(testEncryptionKey),
            ),
          ),
        ),
        [backend, oldStore, current],
      );
    // The part store a 2.x build wrote, unpacked into its records and parts and
    // opened by today's PartStoreBackend. The store is in memory, so it goes back
    // to its folder when its backend is disposed, for the next open.
    case 'partStore':
      final store = loadPartFolder(bucket);
      final backend = PartStoreBackend(store: store);
      return (
        Cellar.withBackends({'default': backend}, defaultBucket: 'default'),
        [backend, _SavePartFolder(backend, store, bucket)],
      );
    case 'encrypted':
      final backend = FileSystemBackend(bucket);
      return (
        Cellar.withBackends(
          {'default': backend},
          defaultBucket: 'default',
          encryption: testEncryption(
            legacy: LegacyEncryption(
              encryptor: const TestObjectEncryptorV2(),
              keyResolver: const FixedKeyResolver(testEncryptionKey),
            ),
          ),
        ),
        [backend],
      );
    default:
      throw ArgumentError('stack $stack is not defined');
  }
}
