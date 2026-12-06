/// The flushes a write makes, in order: the temp's data once, the rename,
/// then the folders, each at the bucket's level.
library;

import 'dart:io' show FileSystemException;
import 'dart:typed_data';

import 'package:cellar/src/backends/file_system/file_system_backend_native.dart';
import 'package:cellar/src/core/durability.dart';
import 'package:cellar/src/core/errors.dart';
import 'package:cellar/src/core/write_options.dart';
import 'package:test/test.dart';

import '../../harness/volatile_file_system.dart';

/// A disk that records the flushes and renames it is asked for.
class RecordingDisk extends VolatileFileSystem {
  final List<String> events = [];

  @override
  Future<void> flush({
    required List<String> files,
    required List<String> folders,
    required Durability level,
  }) {
    events.add('flush ${level.name} files=$files folders=$folders');
    return super.flush(files: files, folders: folders, level: level);
  }

  @override
  Future<void> renameOver(String fromPath, String toPath) {
    events.add('rename');
    return super.renameOver(fromPath, toPath);
  }
}

Uint8List bytes(String text) => Uint8List.fromList(text.codeUnits);

Stream<List<int>> oneChunk() => Stream.value(bytes('streamed'));

void registerFileSystemFlushCallsTests() {
  for (final level in Durability.values) {
    group('at $level', () {
      late RecordingDisk disk;
      late FileSystemBackend backend;
      setUp(() {
        disk = RecordingDisk();
        backend = FileSystemBackend(
          '/store',
          os: disk,
          durability: level,
          tempName: () => '0123456789abcdef',
        );
      });

      final temp =
          '/store/d/k${FileSystemBackend.writeTempSuffix}0123456789abcdef';

      /// [folders] is the key's folder, then the parent of each folder the
      /// write created.
      Future<void> expectOneStoredWrite(
        Future<void> Function() act,
        String folders,
      ) async {
        await act();
        final name = level.name;
        expect(disk.events, [
          'flush $name files=[$temp] folders=[]',
          // The time of the commit is set on the temp after the fill, and at
          // the strict level the temp is flushed again with it.
          if (level == Durability.strict)
            'flush $name files=[$temp] folders=[]',
          'rename',
          'flush $name files=[] folders=[$folders]',
        ]);
      }

      test('write flushes the temp, renames, flushes the folders', () {
        return expectOneStoredWrite(
          () => backend.write('d/k', bytes('x')),
          '/store/d, /, /store',
        );
      });

      test('writeStream flushes the temp, renames, flushes the '
          'folders', () {
        return expectOneStoredWrite(
          () => backend.writeStream('d/k', oneChunk()),
          '/store/d, /, /store',
        );
      });

      test('copy flushes the temp, renames, flushes the folders', () async {
        await backend.write('src', bytes('x'));
        disk.events.clear();
        await expectOneStoredWrite(
          () => backend.copy('src', 'd/k'),
          '/store/d, /store',
        );
      });

      test(
        'a write into an existing folder flushes only that folder',
        () async {
          await backend.write('d/other', bytes('x'));
          disk.events.clear();
          await backend.write('d/k', bytes('y'));
          expect(
            disk.events.last,
            'flush ${level.name} files=[] folders=[/store/d]',
          );
        },
      );

      test('delete flushes the folder of the key', () async {
        await backend.write('d/k', bytes('x'));
        disk.events.clear();
        await backend.delete('d/k');
        expect(disk.events, [
          'flush ${level.name} files=[] folders=[/store/d]',
        ]);
      });

      test('delete of an absent key flushes nothing', () async {
        await backend.delete('d/missing');
        expect(disk.events, isEmpty);
      });

      test('deletePrefix flushes each folder that lost entries once, '
          'and the parent of each folder it removed', () async {
        await backend.write('a/x', bytes('1'));
        await backend.write('a/y', bytes('2'));
        await backend.write('b/sub/z', bytes('3'));
        await backend.write('keep', bytes('4'));
        disk.events.clear();
        await backend.deletePrefix('a');
        expect(disk.events, ['flush ${level.name} files=[] folders=[/store]']);
        disk.events.clear();
        await backend.deletePrefix('b/');
        expect(disk.events, ['flush ${level.name} files=[] folders=[/store]']);
      });

      test('deletePrefix of many objects with metadata flushes each folder '
          'twice: bodies first, then sidecars', () async {
        const options = WriteOptions(contentType: 'a/a');
        for (var i = 0; i < 5; i++) {
          await backend.write('p$i', bytes('x'), options);
        }
        disk.events.clear();
        await backend.deletePrefix('p');
        expect(disk.events, [
          'flush ${level.name} files=[] folders=[/store]',
          'flush ${level.name} files=[] folders=[/store]',
        ]);
      });

      test('delete of an object with metadata flushes after the body and '
          'after the sidecar', () async {
        await backend.write(
          'd/k',
          bytes('x'),
          const WriteOptions(contentType: 'a/a'),
        );
        disk.events.clear();
        await backend.delete('d/k');
        expect(disk.events, [
          'flush ${level.name} files=[] folders=[/store/d]',
          'flush ${level.name} files=[] folders=[/store/d]',
        ]);
      });

      test('a failed flush fails the write and removes the temp', () async {
        final failing = _FailingFlush();
        final b = FileSystemBackend(
          '/store',
          os: failing,
          durability: level,
          tempName: () => '0123456789abcdef',
        );
        await expectLater(
          b.write('d/k', bytes('x')),
          throwsA(
            allOf(
              isA<WriteError>().having((e) => e.key, 'key', 'd/k'),
              isNot(isA<StorageFullError>()),
              isA<WriteError>().having(
                (e) => e.cause,
                'cause',
                isA<FileSystemException>(),
              ),
            ),
          ),
        );
        expect(failing.flushes, 1, reason: 'a failed flush is never retried');
        expect(await failing.fileExists(temp), isFalse);
        expect(await b.exists('d/k'), isFalse);
      });
    });
  }
}

class _FailingFlush extends VolatileFileSystem {
  int flushes = 0;

  @override
  Future<void> flush({
    required List<String> files,
    required List<String> folders,
    required Durability level,
  }) async {
    flushes++;
    throw FileSystemException('flush failed', files.firstOrNull);
  }
}
