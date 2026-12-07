/// The lifecycle pass over a real folder, through `Cellar.atPath`: age and size
/// eviction by the times planted on the files, `canEvict` and `shrinkTo`.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:cellar/cellar.dart';
import 'package:test/test.dart';

import '../../harness/temp_dir.dart';

Uint8List _bytes(int n) => Uint8List.fromList(List<int>.filled(n, 7));

String _key(int i) => 'k${i.toString().padLeft(2, '0')}';

void registerFileSystemLifecycleTests() {
  group('lifecycle on a real folder', () {
    late Directory tempDir;

    setUp(() async {
      tempDir = await makeTempDir('cellar_lifecycle_');
    });

    tearDown(() async {
      if (tempDir.existsSync()) await tempDir.delete(recursive: true);
    });

    /// A cellar over [tempDir] with one bucket `cache` under [lifecycle], and
    /// [count] objects of [size] bytes whose files carry times one day apart,
    /// the first being the oldest.
    Future<Cellar> open(
      Lifecycle lifecycle, {
      int count = 5,
      int size = 10,
    }) async {
      final cellar = Cellar.atPath(
        tempDir.path,
        name: 'lifecycle',
        buckets: {'cache': BucketConfig(lifecycle: lifecycle)},
        defaultBucket: 'cache',
      );
      await cellar.open();
      addTearDown(cellar.dispose);
      for (var i = 0; i < count; i++) {
        await cellar.write(_key(i), _bytes(size));
        File(
          '${tempDir.path}/cache/${_key(i)}',
        ).setLastModifiedSync(DateTime.utc(2020).add(Duration(days: i)));
      }
      return cellar;
    }

    const interval = Duration(days: 30);

    test(
      'size eviction removes the oldest files until the bucket fits',
      () async {
        final cellar = await open(
          const Lifecycle(maxBytes: 25, runInterval: interval),
        );

        await cellar.runLifecycle();

        expect(await cellar.listKeys(''), [_key(3), _key(4)]);
      },
    );

    test('age eviction removes the files older than maxAge', () async {
      final cellar = await open(
        const Lifecycle(
          maxAge: Duration(days: 365 * 3),
          runInterval: interval,
        ),
      );
      // Written now, so no age rule reaches it.
      await cellar.write('fresh', _bytes(10));
      expect((await cellar.listKeys('')).length, 6);

      await cellar.runLifecycle();

      expect(await cellar.listKeys(''), ['fresh']);
    });

    test('canEvict keeps what it refuses, and the others go', () async {
      final asked = <String>[];
      final cellar = await open(
        Lifecycle(
          maxBytes: 20,
          runInterval: interval,
          canEvict: (entry) {
            asked.add(entry.key);
            return entry.key != _key(0);
          },
        ),
      );

      await cellar.runLifecycle();

      expect(asked, contains(_key(0)));
      expect(await cellar.exists(_key(0)), isTrue);
      expect(await cellar.listKeys(''), [_key(0), _key(4)]);
    });

    test('shrinkTo answers the stored bytes left', () async {
      final cellar = await open(
        const Lifecycle(maxBytes: 1000, runInterval: interval),
      );

      expect(await cellar.shrinkTo(25), 20);
      expect(await cellar.listKeys(''), [_key(3), _key(4)]);
      expect(await cellar.shrinkTo(0), 0);
      expect(await cellar.listKeys(''), isEmpty);
    });
  });
}
