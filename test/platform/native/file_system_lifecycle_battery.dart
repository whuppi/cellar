/// The lifecycle pass over a real folder, through `Cellar.withBackends` over a
/// `FileSystemBackend`: age and size
/// eviction by the age stamps and times planted on the files, `canEvict` and
/// `shrinkTo`.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:cellar/backend.dart' show FileSystemBackend;
import 'package:cellar/cellar.dart';
import 'package:test/test.dart';

import '../../harness/temp_dir.dart';

Uint8List _bytes(int n) => Uint8List.fromList(List<int>.filled(n, 7));

String _key(int i) => 'k${i.toString().padLeft(2, '0')}';

void registerFileSystemLifecycleTests() {
  group('lifecycle on a real folder', () {
    late Directory tempDir;
    late List<String> evictionErrors;

    setUp(() async {
      tempDir = await makeTempDir('cellar_lifecycle_');
      evictionErrors = <String>[];
    });

    tearDown(() async {
      if (tempDir.existsSync()) await tempDir.delete(recursive: true);
    });

    /// A cellar over [tempDir] with one bucket `cache` under [lifecycle], and
    /// its backend.
    Future<(Cellar, FileSystemBackend)> openAt(
      Directory folder,
      Lifecycle lifecycle,
    ) async {
      final backend = FileSystemBackend('${folder.path}/cache');
      final cellar = Cellar.withBackends(
        {'cache': backend},
        defaultBucket: 'cache',
        lifecycles: {'cache': lifecycle},
        onLifecycleError: (failure) => evictionErrors.add(
          '${failure.bucket}/${failure.key}: ${failure.error}',
        ),
      );
      await cellar.open();
      return (cellar, backend);
    }

    /// A cellar over [tempDir] with one bucket `cache` under [lifecycle], and
    /// [count] objects of [size] bytes whose age stamps and files carry times
    /// one day apart, the first being the oldest.
    Future<Cellar> open(
      Lifecycle lifecycle, {
      int count = 5,
      int size = 10,
    }) async {
      final (cellar, backend) = await openAt(tempDir, lifecycle);
      addTearDown(() async {
        try {
          await cellar.dispose();
        } finally {
          await backend.dispose();
        }
      });
      final stamps = backend.capabilities.ageStamps!;
      for (var i = 0; i < count; i++) {
        await cellar.write(_key(i), _bytes(size));
        final when = DateTime.utc(2020).add(Duration(days: i));
        File('${tempDir.path}/cache/${_key(i)}').setLastModifiedSync(when);
        await stamps.stamp(
          _key(i),
          agedFrom: when,
          ifMatch: (await backend.head(_key(i)))!.etag!,
        );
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

        expect(evictionErrors, isEmpty);
        expect(await cellar.listKeys(''), [_key(3), _key(4)]);
      },
    );

    test('age eviction removes the files older than maxAge', () async {
      const lifecycle = Lifecycle(
        maxAge: Duration(days: 365 * 3),
        runInterval: interval,
      );
      final cellar = await open(lifecycle);
      // Written now, so no age rule reaches it.
      await cellar.write('fresh', _bytes(10));
      expect((await cellar.listKeys('')).length, 6);

      // The first run only saves the clock (P2). A second run over the same
      // folder ages against that saved clock.
      await cellar.dispose();
      final (second, secondBackend) = await openAt(tempDir, lifecycle);
      addTearDown(() async {
        try {
          await second.dispose();
        } finally {
          await secondBackend.dispose();
        }
      });
      await second.open();

      await second.runLifecycle();

      expect(evictionErrors, isEmpty);
      expect(await second.listKeys(''), ['fresh']);
    });

    test('canEvict keeps what it refuses, and the others go', () async {
      final asked = <String>[];
      final cellar = await open(
        Lifecycle(
          maxBytes: 20,
          runInterval: interval,
          canEvict: (eviction) {
            asked.add(eviction.entry.key);
            return eviction.entry.key != _key(0);
          },
        ),
      );

      await cellar.runLifecycle();

      expect(evictionErrors, isEmpty);
      expect(asked, contains(_key(0)));
      expect(await cellar.exists(_key(0)), isTrue);
      expect(await cellar.listKeys(''), [_key(0), _key(4)]);
    });

    test('shrinkTo answers the stored bytes left', () async {
      final cellar = await open(
        const Lifecycle(maxBytes: 1000, runInterval: interval),
      );

      expect(await cellar.shrinkTo(25), 20);
      expect(evictionErrors, isEmpty);
      expect(await cellar.listKeys(''), [_key(3), _key(4)]);
      expect(await cellar.shrinkTo(0), 0);
      expect(await cellar.listKeys(''), isEmpty);
    });
  });
}
