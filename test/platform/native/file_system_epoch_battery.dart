/// The clock file's epoch: a change a running instance must obey, and the
/// bytes a commit writes back.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cellar/src/format/binary_layout.dart';
import 'package:cellar/src/format/specs/file_system/format_2_0.dart'
    show fileSystemClockLayout2_0;
import 'package:cellar/backend.dart' hide FileSystemBackend;
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:test/test.dart';

import '../../harness/temp_dir.dart';

Uint8List _bytes(String text) => Uint8List.fromList(utf8.encode(text));

/// The clock file of the bucket at [bucket].
String _clockPath(String bucket) => '$bucket/.cellar/clock';

/// The epoch the clock file of [bucket] holds: its first eight bytes, least
/// significant first.
Future<int> _epochOf(String bucket) async {
  final bytes = await File(_clockPath(bucket)).readAsBytes();
  return decodeLayout(fileSystemClockLayout2_0, bytes)['epoch']!;
}

/// Writes [epoch] into the first eight bytes of the clock file of [bucket],
/// as a newer build does when it changes the mark.
Future<void> _raiseEpoch(String bucket, int epoch) async {
  final file = File(_clockPath(bucket));
  final fields = decodeLayout(
    fileSystemClockLayout2_0,
    await file.readAsBytes(),
  );
  await file.writeAsBytes(
    encodeLayout(fileSystemClockLayout2_0, {...fields, 'epoch': epoch}),
  );
}

/// Rewrites the mark of [bucket] with [extra] fields added.
Future<void> _addToMark(String bucket, Map<String, Object?> extra) async {
  final file = File('$bucket/.cellar/format');
  final mark = (jsonDecode(await file.readAsString()) as Map)
      .cast<String, Object?>();
  await file.writeAsString(jsonEncode({...mark, ...extra}));
}

void registerFileSystemEpochTests() {
  group('the epoch of the clock file', () {
    late Directory root;
    late String bucket;

    setUp(() async {
      root = await makeTempDir('fs_epoch_');
      bucket = '${root.path}/bucket';
    });
    tearDown(() async => root.delete(recursive: true));

    test(
      'an epoch and a writer raised while an instance is open: its next write '
      'reads the mark and refuses, and writes nothing',
      () async {
        final running = FileSystemBackend(bucket);
        addTearDown(running.dispose);
        await running.write('a', _bytes('one'));

        await _addToMark(bucket, {'writer': 1});
        await _raiseEpoch(bucket, 1);

        await expectLater(
          running.write('b', _bytes('two')),
          throwsA(
            isA<IncompatibleStoreError>().having(
              (error) => error.readable,
              'readable',
              isTrue,
            ),
          ),
        );
        final reader = FileSystemBackend(bucket);
        addTearDown(reader.dispose);
        expect(await reader.exists('b'), isFalse);
      },
    );

    test('a head of a missing key throws, and does not answer null, when the '
        'epoch was raised under a running instance', () async {
      final running = FileSystemBackend(bucket);
      addTearDown(running.dispose);
      await running.write('a', _bytes('one'));

      await _addToMark(bucket, {'reader': 1});
      await _raiseEpoch(bucket, 1);

      await expectLater(
        running.head('missing'),
        throwsA(isA<IncompatibleStoreError>()),
      );
    });

    test('a commit writes the epoch it read back, unchanged', () async {
      final first = FileSystemBackend(bucket);
      await first.write('a', _bytes('one'));
      await first.dispose();
      await _raiseEpoch(bucket, 5);

      final second = FileSystemBackend(bucket);
      addTearDown(second.dispose);
      await second.write('x', _bytes('two'));

      expect(await _epochOf(bucket), 5);
    });
  });
}
