/// The format mark of the file system: what a newer build's mark makes an
/// older build refuse, what it keeps, and what a new bucket writes.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cellar/backend.dart' hide FileSystemBackend;
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:test/test.dart';

import '../../harness/gate_refusal_matcher.dart';
import '../../harness/temp_dir.dart';

Uint8List _bytes(String text) => Uint8List.fromList(utf8.encode(text));

/// The mark file of the bucket at [bucket].
String _markPath(String bucket) => '$bucket/.cellar/format';

/// Every file under [root] with its size, keyed by its path below [root]. The
/// lock files are left out: a build that may not change the store may still
/// take its locks.
Future<Map<String, int>> _tree(String root) async {
  final out = <String, int>{};
  await for (final entity in Directory(root).list(recursive: true)) {
    if (entity is! File) continue;
    final path = entity.path.substring(root.length).replaceAll(r'\', '/');
    if (path.startsWith('/.cellar/locks/')) continue;
    out[path] = await entity.length();
  }
  return out;
}

/// Rewrites the mark of [bucket] with [extra] fields added.
Future<void> _addToMark(String bucket, Map<String, Object?> extra) async {
  final file = File(_markPath(bucket));
  final mark = (jsonDecode(await file.readAsString()) as Map)
      .cast<String, Object?>();
  await file.writeAsString(jsonEncode({...mark, ...extra}));
}

Future<Map<String, Object?>> _readMark(String bucket) async =>
    (jsonDecode(await File(_markPath(bucket)).readAsString()) as Map)
        .cast<String, Object?>();

void registerFileSystemMarkTests() {
  group('the format mark a newer build leaves', () {
    test(
      'a writer gate refuses a change with the one shape, and reads on',
      () async {
        final folder = await makeTempDir('fs_gate_w_');
        addTearDown(() => folder.delete(recursive: true));
        final bucket = '${folder.path}/bucket';
        final owner = FileSystemBackend(bucket);
        await owner.write('a', _bytes('one'));
        await owner.dispose();
        await _addToMark(bucket, {'writer': 1});

        final later = FileSystemBackend(bucket);
        addTearDown(later.dispose);
        expect(await later.read('a'), _bytes('one'));
        await expectLater(
          later.write('b', _bytes('two')),
          throwsA(
            gateRefusal(owner: 'file_system', readable: true, requiredMinor: 1),
          ),
        );
      },
    );

    test('a reader gate refuses every call with the one shape', () async {
      final folder = await makeTempDir('fs_gate_r_');
      addTearDown(() => folder.delete(recursive: true));
      final bucket = '${folder.path}/bucket';
      final owner = FileSystemBackend(bucket);
      await owner.write('a', _bytes('one'));
      await owner.dispose();
      await _addToMark(bucket, {'reader': 1});

      final later = FileSystemBackend(bucket);
      addTearDown(later.dispose);
      await expectLater(
        later.read('a'),
        throwsA(
          gateRefusal(owner: 'file_system', readable: false, requiredMinor: 1),
        ),
      );
    });

    late Directory root;
    late String bucket;

    setUp(() async {
      root = await makeTempDir('fs_mark_');
      bucket = '${root.path}/bucket';
    });
    tearDown(() async {
      await root.delete(recursive: true);
    });

    test('a mark that says writer 1 refuses every change, reads on, and '
        'leaves the folder as it was', () async {
      final first = FileSystemBackend(bucket);
      await first.write('a', _bytes('one'));
      await first.dispose();
      await _addToMark(bucket, {'writer': 1});

      final later = FileSystemBackend(bucket);
      addTearDown(later.dispose);
      expect(await later.read('a'), _bytes('one'));
      final before = await _tree(bucket);

      for (final change in <Future<Object?> Function()>[
        () => later.write('b', _bytes('two')),
        () => later.delete('a'),
        () => later.capabilities.clearer!.clear(),
      ]) {
        await expectLater(
          change(),
          throwsA(
            isA<IncompatibleStoreError>().having(
              (error) => error.readable,
              'readable',
              isTrue,
            ),
          ),
        );
      }
      expect(await _tree(bucket), before);
    });

    test(
      'a mark that says reader 1 refuses every call and changes nothing',
      () async {
        final first = FileSystemBackend(bucket);
        await first.write('a', _bytes('one'));
        await first.dispose();
        await _addToMark(bucket, {'reader': 1});

        final later = FileSystemBackend(bucket);
        addTearDown(later.dispose);
        final before = await _tree(bucket);
        await expectLater(
          later.read('a'),
          throwsA(
            isA<IncompatibleStoreError>().having(
              (error) => error.readable,
              'readable',
              isFalse,
            ),
          ),
        );
        await expectLater(
          later.write('b', _bytes('two')),
          throwsA(isA<IncompatibleStoreError>()),
        );
        expect(await _tree(bucket), before);
      },
    );

    test(
      'a mark with an unknown field and a higher minor is kept byte for byte '
      'through a write',
      () async {
        await Directory('$bucket/.cellar').create(recursive: true);
        const injected = '{"v":2,"born":2,"minor":1,"future":"keep"}';
        await File(_markPath(bucket)).writeAsString(injected);

        final backend = FileSystemBackend(bucket);
        addTearDown(backend.dispose);
        await backend.write('b', _bytes('two'));

        expect(await File(_markPath(bucket)).readAsString(), injected);
      },
    );

    test(
      'a clear leaves the mark as it was, unknown fields included',
      () async {
        await Directory('$bucket/.cellar').create(recursive: true);
        const injected = '{"v":2,"born":2,"minor":1,"future":"keep"}';
        await File(_markPath(bucket)).writeAsString(injected);

        final backend = FileSystemBackend(bucket);
        addTearDown(backend.dispose);
        await backend.write('a', _bytes('one'));
        await backend.capabilities.clearer!.clear();

        expect(await File(_markPath(bucket)).readAsString(), injected);
      },
    );

    test('a new bucket with only a volume has the mark born at 2', () async {
      final backend = FileSystemBackend(bucket);
      addTearDown(backend.dispose);
      await backend.capabilities.volumes!.create('db');

      final mark = await _readMark(bucket);
      expect(mark['v'], 2);
      expect(mark['born'], 2);
      expect(mark['minor'], 0);
    });
  });

  group('the sidecar\'s modified time', () {
    late Directory root;

    setUp(() async => root = await makeTempDir('fs_mark_time_'));
    tearDown(() async => root.delete(recursive: true));

    test('a sidecar whose modified is the body time cut to seconds does not answer '
        'the revision etag', () async {
      final bucket = '${root.path}/bucket';
      final backend = FileSystemBackend(bucket);
      addTearDown(backend.dispose);
      await backend.write('a', _bytes('one'));
      final etag = (await backend.head('a'))!.etag;

      final body = File('$bucket/a');
      final sidecar = File('$bucket/a.meta.json');
      final time = body.lastModifiedSync();
      final cut = DateTime.fromMillisecondsSinceEpoch(
        time.millisecondsSinceEpoch - time.millisecondsSinceEpoch % 1000,
        isUtc: time.isUtc,
      );
      final json = (jsonDecode(await sidecar.readAsString()) as Map)
          .cast<String, Object?>();
      final body0 = (json['body'] as Map).cast<String, Object?>();
      body0['modified'] = cut.microsecondsSinceEpoch;
      await sidecar.writeAsString(jsonEncode(json));

      // The time matches exactly or not at all: a time cut to seconds is not
      // the body's time, so the entry does not describe the body.
      final reopened = FileSystemBackend(bucket);
      addTearDown(reopened.dispose);
      expect((await reopened.head('a'))!.etag, isNot(etag));
    });

    test(
      'a sidecar whose modified is one second off does not answer the revision '
      'etag',
      () async {
        final bucket = '${root.path}/bucket';
        final backend = FileSystemBackend(bucket);
        addTearDown(backend.dispose);
        await backend.write('a', _bytes('one'));
        final etag = (await backend.head('a'))!.etag;

        final body = File('$bucket/a');
        final sidecar = File('$bucket/a.meta.json');
        final time = body.lastModifiedSync();
        final off = DateTime.fromMillisecondsSinceEpoch(
          time.millisecondsSinceEpoch -
              time.millisecondsSinceEpoch % 1000 -
              1000,
          isUtc: time.isUtc,
        );
        final json = (jsonDecode(await sidecar.readAsString()) as Map)
            .cast<String, Object?>();
        final body0 = (json['body'] as Map).cast<String, Object?>();
        body0['modified'] = off.microsecondsSinceEpoch;
        await sidecar.writeAsString(jsonEncode(json));

        final reopened = FileSystemBackend(bucket);
        addTearDown(reopened.dispose);
        expect((await reopened.head('a'))!.etag, isNot(etag));
      },
    );
  });
}
