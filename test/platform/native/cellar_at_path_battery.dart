import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:cellar/cellar.dart';

import '../../harness/temp_dir.dart';

void registerCellarAtPathTests() {
  group('Cellar.atPath on a real folder', () {
    late Directory tempDir;

    setUp(() async {
      tempDir = await makeTempDir('cellar_atpath_');
    });

    tearDown(() async {
      if (tempDir.existsSync()) await tempDir.delete(recursive: true);
    });

    group('Cellar.atPath notices', () {
      test('a volume with file locks tells nothing, and a callback that throws '
          'fails no open and no write', () async {
        final notices = <String>[];
        final quiet = Cellar.atPath(
          tempDir.path,
          name: 'notices',
          onNotice: notices.add,
        );
        await quiet.open();
        await quiet.write('a', Uint8List.fromList([1, 2, 3]));
        await quiet.close();
        expect(notices, isEmpty);

        final throwing = Cellar.atPath(
          tempDir.path,
          name: 'notices',
          onNotice: (_) => throw StateError('the callback failed'),
        );
        await throwing.open();
        await throwing.write('b', Uint8List.fromList([4]));
        expect(await throwing.read('b'), Uint8List.fromList([4]));
        await throwing.close();
      });
    });

    group('Cellar.atPath', () {
      test('default bucket writes to {path}/default', () async {
        final cellar = Cellar.atPath(tempDir.path, name: 'exports');
        await cellar.open();

        await cellar.write('a', Uint8List.fromList([1, 2, 3]));
        expect(
          File('${tempDir.path}/default/a').existsSync(),
          isTrue,
          reason: 'default bucket should land under {path}/default/',
        );

        await cellar.close();
      });

      test('multi-bucket lays out as {path}/{bucket}/...', () async {
        final cellar = Cellar.atPath(
          tempDir.path,
          name: 'exports',
          buckets: {
            'main': const BucketConfig(),
            'cache': const BucketConfig(),
          },
          defaultBucket: 'main',
        );
        await cellar.open();

        await cellar.write('a', Uint8List.fromList([1]));
        await cellar.write('b', Uint8List.fromList([2]), bucket: 'cache');

        expect(File('${tempDir.path}/main/a').existsSync(), isTrue);
        expect(File('${tempDir.path}/cache/b').existsSync(), isTrue);

        await cellar.close();
      });

      test('keyPrefix prefixes keys in every bucket', () async {
        final cellar = Cellar.atPath(
          tempDir.path,
          name: 'exports',
          buckets: {
            'main': const BucketConfig(),
            'cache': const BucketConfig(),
          },
          defaultBucket: 'main',
          keyPrefix: 'user/alice',
        );
        await cellar.open();

        await cellar.write('photos/x', Uint8List.fromList([1]));
        await cellar.write('thumb/y', Uint8List.fromList([2]), bucket: 'cache');

        expect(
          File('${tempDir.path}/main/user/alice/photos/x').existsSync(),
          isTrue,
        );
        expect(
          File('${tempDir.path}/cache/user/alice/thumb/y').existsSync(),
          isTrue,
        );

        await cellar.close();
      });

      test('rejects unknown defaultBucket', () {
        expect(
          () => Cellar.atPath(
            tempDir.path,
            name: 'exports',
            buckets: {'main': const BucketConfig()},
            defaultBucket: 'cache',
          ),
          throwsArgumentError,
        );
      });

      test('rejects invalid bucket names', () {
        expect(
          () => Cellar.atPath(
            tempDir.path,
            name: 'exports',
            buckets: {'Main': const BucketConfig()},
            defaultBucket: 'Main',
          ),
          throwsArgumentError,
        );
      });

      test('operations on unopened cellar throw StateError', () {
        final cellar = Cellar.atPath(tempDir.path, name: 'exports');
        expect(
          () => cellar.write('a', Uint8List.fromList([1])),
          throwsA(isA<StateError>()),
        );
      });

      test('open() is idempotent', () async {
        final cellar = Cellar.atPath(tempDir.path, name: 'exports');
        await cellar.open();
        await cellar.open(); // should be a no-op, not throw
        await cellar.write('a', Uint8List.fromList([1]));
        expect(File('${tempDir.path}/default/a').existsSync(), isTrue);
        await cellar.close();
      });

      test(
        'an open that fails in the wipe of a later bucket rethrows that error, '
        'and open can be called again once the cause is gone',
        () async {
          // A folder nobody may read where the scratch bucket's belongs: opening
          // it fails.
          final blocked = Directory('${tempDir.path}/cache')..createSync();
          File('${blocked.path}/a').writeAsStringSync('x');
          Process.runSync('chmod', ['000', blocked.path]);
          addTearDown(() => Process.runSync('chmod', ['755', blocked.path]));
          Cellar make() => Cellar.atPath(
            tempDir.path,
            name: 'exports',
            buckets: {
              'main': const BucketConfig(),
              'cache': BucketConfig(lifecycle: Lifecycle.scratch()),
            },
            defaultBucket: 'main',
          );
          final cellar = make();

          final error = await cellar.open().then<Object?>(
            (_) => null,
            onError: (Object e) => e,
          );
          expect(error, isNotNull);
          expect(cellar.isOpen, isFalse);
          final again = await cellar.open().then<Object?>(
            (_) => null,
            onError: (Object e) => e,
          );
          expect(again.runtimeType, error.runtimeType);

          Process.runSync('chmod', ['755', blocked.path]);
          await cellar.open();
          await cellar.write('b', Uint8List.fromList([1]), bucket: 'cache');
          expect(File('${tempDir.path}/cache/b').existsSync(), isTrue);
          expect(File('${tempDir.path}/cache/a').existsSync(), isFalse);
          await cellar.close();
        },
        // The folder is made unreadable with chmod, which Windows has not.
        skip: Platform.isWindows ? 'POSIX permissions' : false,
      );

      test('close() prevents re-open', () async {
        final cellar = Cellar.atPath(tempDir.path, name: 'exports');
        await cellar.open();
        await cellar.close();
        expect(() => cellar.open(), throwsA(isA<StateError>()));
      });
    });
  });
}
