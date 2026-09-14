import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:cellar/cellar.dart';

import '../../harness/temp_dir.dart';

void main() {
  late Directory tempDir;

  setUp(() async {
    tempDir = await makeTempDir('cellar_atpath_');
  });

  tearDown(() async {
    if (tempDir.existsSync()) await tempDir.delete(recursive: true);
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
        buckets: {'main': const BucketConfig(), 'cache': const BucketConfig()},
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
        buckets: {'main': const BucketConfig(), 'cache': const BucketConfig()},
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

    test('close() prevents re-open', () async {
      final cellar = Cellar.atPath(tempDir.path, name: 'exports');
      await cellar.open();
      await cellar.close();
      expect(() => cellar.open(), throwsA(isA<StateError>()));
    });
  });
}
