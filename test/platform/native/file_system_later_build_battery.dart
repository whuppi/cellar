/// What a 2.0.0 build never reads, lists or removes under its reserved folder:
/// a file a later build wrote there.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:test/test.dart';

import '../../harness/temp_dir.dart';

Uint8List _bytes(String text) => Uint8List.fromList(utf8.encode(text));

void registerFileSystemLaterBuildTests() {
  group('a file a later build wrote under .cellar/', () {
    late Directory root;
    late String bucket;

    setUp(() async {
      root = await makeTempDir('fs_later_');
      bucket = '${root.path}/bucket';
    });
    tearDown(() async => root.delete(recursive: true));

    test(
      '.cellar/later/x survives an open, a sweep and a write, and is in no '
      'listing',
      () async {
        await Directory('$bucket/.cellar/later').create(recursive: true);
        final injected = _bytes('later');
        await File('$bucket/.cellar/later/x').writeAsBytes(injected);

        final backend = FileSystemBackend(bucket);
        addTearDown(backend.dispose);
        await backend.write('a', _bytes('one'));
        await backend.sweep();

        expect(
          await File('$bucket/.cellar/later/x').readAsBytes(),
          injected,
        );
        final keys = await backend.walk('').map((entry) => entry.key).toList();
        expect(keys, ['a']);
      },
    );
  });
}
