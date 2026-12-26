/// The record of a bucket's marks and size over a real folder: hidden from
/// listings and sizes, saved at close, and loaded by the next open, through
/// `Cellar.withBackends` over a `FileSystemBackend` as well.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:cellar/cellar.dart';
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:test/test.dart';

import '../../batteries/state_record_battery.dart';
import '../../batteries/state_scope_battery.dart';
import '../../harness/file_of.dart';
import '../../harness/temp_dir.dart';
import 'cellar_at_path.dart';

String _key(int i) => 'k${i.toString().padLeft(3, '0')}';

void registerFileSystemStateTests() {
  group('bucket state on the filesystem', () {
    late Directory tempRoot;
    var counter = 0;
    setUpAll(() async => tempRoot = await makeTempDir('state_fs_'));
    tearDownAll(() async {
      try {
        await tempRoot.delete(recursive: true);
      } on FileSystemException {
        // A failed delete is ignored: the folder is left in the temp area.
      }
    });

    String folder() => '${tempRoot.path}/${counter++}';

    FileSystemBackend trackedScope() {
      final backend = FileSystemBackend(folder());
      addTearDown(backend.dispose);
      return backend;
    }

    runStateScopeBattery('FileSystemBackend on a real folder', trackedScope);
    runStateRecordBattery('FileSystemBackend on a real folder', () {
      final path = folder();
      return () => FileSystemBackend(path);
    });

    test('an object that was only materialized is kept by the next pass that '
        'evicts its unread neighbours', () async {
      final evictionErrors = <String>[];
      final cellar = cellarAtPath(
        folder(),
        name: 'state',
        buckets: {
          'cache': const BucketConfig(
            lifecycle: Lifecycle(
              maxBytes: 100,
              order: EvictionOrder.unreadFirst,
              runInterval: Duration(days: 30),
            ),
          ),
        },
        defaultBucket: 'cache',
        onLifecycleError: (failure) => evictionErrors.add(
          '${failure.bucket}/${failure.key}: ${failure.error}',
        ),
      );
      await cellar.open();
      addTearDown(cellar.disposeWithBackends);
      for (var i = 0; i < 20; i++) {
        await cellar.write(_key(i), Uint8List(10));
      }
      final handle = fileOf(await cellar.materialize(_key(0)));
      expect(File(handle.path).existsSync(), isTrue);
      await handle.dispose();

      await cellar.runLifecycle(bucket: 'cache');

      expect(evictionErrors, isEmpty);
      expect((await cellar.listKeys('')).toList()..sort(), [
        _key(0),
        for (var i = 11; i < 20; i++) _key(i),
      ]);
    });

    test('through Cellar.atPath: an object read before a restart is kept, and '
        'the record is no object', () async {
      final evictionErrors = <String>[];
      Cellar open(Lifecycle lifecycle, String path) => cellarAtPath(
        path,
        name: 'state',
        buckets: {'cache': BucketConfig(lifecycle: lifecycle)},
        defaultBucket: 'cache',
        onLifecycleError: (failure) => evictionErrors.add(
          '${failure.bucket}/${failure.key}: ${failure.error}',
        ),
      );
      const read = Lifecycle(
        maxBytes: 100,
        order: EvictionOrder.unreadFirst,
        runInterval: Duration(days: 30),
      );
      final path = folder();

      final first = open(read, path);
      await first.open();
      for (var i = 0; i < 20; i++) {
        await first.write(_key(i), Uint8List(10));
      }
      await first.read(_key(0));
      await first.disposeWithBackends();

      final second = open(read, path);
      await second.open();
      addTearDown(second.disposeWithBackends);
      await second.runLifecycle(bucket: 'cache');

      expect(evictionErrors, isEmpty);
      expect((await second.listKeys('')).toList()..sort(), [
        _key(0),
        for (var i = 11; i < 20; i++) _key(i),
      ]);
      expect(await second.storedBytes(), 100);
      expect(await second.storedBytes(prefix: ''), 100);
    });
  });
}
