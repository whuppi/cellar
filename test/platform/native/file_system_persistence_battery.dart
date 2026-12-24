import 'package:cellar/cellar.dart';
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:cellar/src/backends/file_system/os/current_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/platform/linux/linux_file_system_os.dart';
import 'package:test/test.dart';

import '../../harness/temp_dir.dart';
import '../../harness/timeouts.dart';

/// A system whose cache folder it cleans file by file.
final class _CleaningOs extends LinuxFileSystemOs {
  @override
  bool get cacheRootIsCleanedFileByFile => true;
}

/// What the system may delete on a native folder: the backend that holds the
/// folder answers from its placement and its OS seam.
void registerFileSystemPersistenceTests() {
  group('Cellar persistence over folders', () {
    test(
      'a filesystem backend answers persistent, and best effort only when '
      'placed purgeable on a system that cleans that folder file by file',
      () async {
        final folder = await makeTempDir('cellar_persistence_');
        addTearDown(() => folder.delete(recursive: true));
        final keeping = fileSystemBackendWithSeams(
          '${folder.path}/keeping',
          purgeable: true,
          os: LinuxFileSystemOs(),
        );
        final cleaning = fileSystemBackendWithSeams(
          '${folder.path}/cleaning',
          purgeable: true,
          os: _CleaningOs(),
        );
        final lasting = fileSystemBackendWithSeams(
          '${folder.path}/lasting',
          os: _CleaningOs(),
        );
        addTearDown(keeping.dispose);
        addTearDown(cleaning.dispose);
        addTearDown(lasting.dispose);

        expect(
          await keeping.capabilities.persistence!.state(),
          StoragePersistence.persistent,
        );
        expect(
          await keeping.capabilities.persistence!.request(),
          StoragePersistence.persistent,
        );
        expect(
          await cleaning.capabilities.persistence!.state(),
          StoragePersistence.bestEffort,
        );
        expect(
          await cleaning.capabilities.persistence!.request(),
          StoragePersistence.bestEffort,
        );
        expect(
          await lasting.capabilities.persistence!.state(),
          StoragePersistence.persistent,
        );
      },
      timeout: t(10),
    );

    test(
      'a cellar that placed its buckets answers what each backend reports',
      () async {
        final support = await makeTempDir('cellar_support_');
        final cache = await makeTempDir('cellar_cache_');
        addTearDown(() async {
          await support.delete(recursive: true);
          await cache.delete(recursive: true);
        });
        final cellar = Cellar(
          name: 'app',
          roots: StorageRoots(persistent: support.path, purgeable: cache.path),
          buckets: {
            'main': BucketConfig(),
            'thumbs': BucketConfig(lifecycle: Lifecycle.cache(maxBytes: 1024)),
          },
          defaultBucket: 'main',
        );
        await cellar.open();
        addTearDown(cellar.dispose);
        final cleaned = currentFileSystemOs().cacheRootIsCleanedFileByFile;
        expect(await cellar.persistence(), StoragePersistence.persistent);
        expect(
          await cellar.persistence(bucket: 'thumbs'),
          cleaned
              ? StoragePersistence.bestEffort
              : StoragePersistence.persistent,
        );
        expect(
          await cellar.requestPersistence(),
          StoragePersistence.persistent,
        );
        expect(
          await cellar.requestPersistence(bucket: 'thumbs'),
          cleaned
              ? StoragePersistence.bestEffort
              : StoragePersistence.persistent,
        );
      },
      timeout: t(10),
    );

    test(
      'a cellar over filesystem backends answers what each backend says',
      () async {
        final folder = await makeTempDir('cellar_given_');
        addTearDown(() => folder.delete(recursive: true));
        final backend = fileSystemBackendWithSeams(
          folder.path,
          purgeable: true,
          os: _CleaningOs(),
        );
        addTearDown(backend.dispose);
        final cellar = Cellar.withBackends({
          'main': backend,
        }, defaultBucket: 'main');
        await cellar.open();
        addTearDown(cellar.dispose);

        expect(await cellar.persistence(), StoragePersistence.bestEffort);
        expect(
          await cellar.requestPersistence(),
          StoragePersistence.bestEffort,
        );
      },
      timeout: t(10),
    );
  });
}
