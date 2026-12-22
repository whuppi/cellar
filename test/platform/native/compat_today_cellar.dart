// vm-only: today's cellar over a release's store folder, as the migration guide
// opens a 1.0.0 folder after upgrading. Shared by the cross-version battery and the
// committed fixtures battery.
library;

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart';

import '../../../tool/compat/api_2/encryptor.dart';
import '../../../tool/compat/core/test_encryptor.dart';
import '../../harness/fake_encryptor.dart';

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
    case 'chunked':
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
    case 'encrypted':
      final backend = FileSystemBackend(bucket);
      return (
        Cellar.withBackends(
          {'default': backend},
          defaultBucket: 'default',
          encryption: CellarEncryption(
            encryptor: const TestObjectEncryptorV2(),
            keyResolver: const FixedKeyResolver(testEncryptionKey),
          ),
        ),
        [backend],
      );
    default:
      throw ArgumentError('stack $stack is not defined');
  }
}
