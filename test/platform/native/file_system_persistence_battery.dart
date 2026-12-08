import 'package:cellar/cellar.dart';
import 'package:test/test.dart';

import '../../harness/temp_dir.dart';
import '../../harness/timeouts.dart';

/// What the system may delete on a native folder: the cache root only, and
/// only when the cellar placed the folder itself.
void registerFileSystemPersistenceTests() {
  group('Cellar persistence over folders', () {
    test(
      'a cellar that placed its buckets answers persistent for a plain bucket '
      'and best effort for one in the cache root',
      () async {
        final support = await makeTempDir('cellar_support_');
        final cache = await makeTempDir('cellar_cache_');
        addTearDown(() async {
          await support.delete(recursive: true);
          await cache.delete(recursive: true);
        });
        final cellar = Cellar(
          name: 'app',
          roots: StorageRoots(support: support.path, cache: cache.path),
          buckets: {
            'main': BucketConfig(),
            'thumbs': BucketConfig(lifecycle: Lifecycle.cache(maxBytes: 1024)),
          },
          defaultBucket: 'main',
        );
        await cellar.open();
        addTearDown(cellar.dispose);

        expect(await cellar.persistence(), StoragePersistence.persistent);
        expect(
          await cellar.persistence(bucket: 'thumbs'),
          StoragePersistence.bestEffort,
        );
        expect(
          await cellar.requestPersistence(),
          StoragePersistence.persistent,
        );
        expect(
          await cellar.requestPersistence(bucket: 'thumbs'),
          StoragePersistence.bestEffort,
        );
      },
      timeout: t(10),
    );

    test('a cellar over a path it was given cannot tell', () async {
      final folder = await makeTempDir('cellar_at_path_');
      addTearDown(() => folder.delete(recursive: true));
      final cellar = Cellar.atPath(folder.path, name: 'exports');
      await cellar.open();
      addTearDown(cellar.dispose);

      expect(await cellar.persistence(), StoragePersistence.unknown);
      expect(await cellar.requestPersistence(), StoragePersistence.unknown);
    }, timeout: t(10));
  });
}
