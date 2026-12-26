/// A size limit kept as writes happen, over a real folder, through
/// `Cellar.withBackends` over a `FileSystemBackend`: `enforceOnWrite` keeps the
/// bucket within its limit and announces each eviction.
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:cellar/cellar.dart';
import 'package:test/test.dart';

import '../../harness/step_log.dart';
import '../../harness/temp_dir.dart';
import 'cellar_at_path.dart';

Uint8List _bytes(int n) => Uint8List.fromList(List<int>.filled(n, 7));

String _key(int i) => 'a/b/k${i.toString().padLeft(2, '0')}';

/// What a fresh listing of the bucket adds up.
Future<int> _listed(Cellar cellar) async {
  var total = 0;
  String? cursor;
  for (var i = 0; i < 1000; i++) {
    final page = await cellar.listPage('', cursor: cursor, limit: 25);
    for (final entry in page.entries) {
      total += entry.storedBytes;
    }
    cursor = page.cursor;
    if (cursor == null) return total;
  }
  fail('a listing did not end');
}

void registerFileSystemEnforceOnWriteTests() {
  group('enforceOnWrite on a real folder', () {
    late Directory tempDir;

    setUp(() async {
      tempDir = await makeTempDir('cellar_enforce_');
    });

    tearDown(() async {
      if (tempDir.existsSync()) await tempDir.delete(recursive: true);
    });

    test('60 writes keep the bucket within its limit, and each eviction is '
        'announced with its reason', () async {
      final evicted = <String>[];
      final reasons = <EvictionReason>[];
      final errors = <String?>[];
      final cellar = cellarAtPath(
        tempDir.path,
        name: 'enforce',
        buckets: {
          'cache': BucketConfig(
            lifecycle: Lifecycle(
              maxBytes: 600,
              enforceOnWrite: true,
              runInterval: const Duration(days: 30),
              onEvicted: (eviction) {
                evicted.add(eviction.entry.key);
                reasons.add(eviction.reason);
              },
            ),
          ),
        },
        defaultBucket: 'cache',
        onLifecycleError: (failure) => errors.add(failure.key),
      );
      await cellar.open();
      addTearDown(cellar.dispose);
      final announced = <String>[];
      final done = Completer<void>();
      final sub = cellar.changes.listen((change) {
        if (change is KeyChanged) announced.add(change.key);
      }, onDone: done.complete);

      for (var i = 0; i < 60; i++) {
        await cellar.write(_key(i), _bytes(20));
        expect(await cellar.storedBytes(), lessThanOrEqualTo(600));
      }
      expect(errors, isEmpty);
      final listed = await _listed(cellar);
      final stored = await cellar.storedBytes();
      await cellar.disposeWithBackends();
      await done.future.boundedStep(
        const Duration(seconds: 10),
        'the changes stream ends',
      );
      await sub.cancel();

      expect(listed, stored);
      expect(listed, lessThanOrEqualTo(600));
      expect(evicted, isNotEmpty);
      expect(reasons.every((r) => r == EvictionReason.maxBytes), isTrue);
      for (final key in evicted) {
        expect(announced.where((k) => k == key), hasLength(2), reason: key);
      }
      expect(evicted, [for (var i = 0; i < evicted.length; i++) _key(i)]);
    });
  });
}
