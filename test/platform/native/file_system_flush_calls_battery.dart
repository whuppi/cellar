/// The flushes a write makes, in order: the body and sidecar temps together
/// in one file flush, the renames, then the folders, each at the bucket's
/// level.
library;

import 'dart:io' show FileSystemException;
import 'dart:typed_data';

import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:cellar/src/contract/durability.dart';
import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/contract/write_options.dart';
import 'package:cellar/src/rules/key_validation.dart' show sidecarSuffix;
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
    events.add('rename $toPath');
    return super.renameOver(fromPath, toPath);
  }
}

Uint8List bytes(String text) => Uint8List.fromList(text.codeUnits);

Stream<List<int>> oneChunk() => Stream.value(bytes('streamed'));

/// The nonces a backend hands out, counted from zero; each one drawn is added
/// to [drawn], so a test reads the names that really went to the disk.
String Function() _countingNonce(List<String> drawn) => () {
  final nonce = drawn.length.toRadixString(16).padLeft(16, '0');
  drawn.add(nonce);
  return nonce;
};

/// The write temp a commit names in [folder] with [nonce]. The batteries'
/// backends are given the owner `fedcba9876543210`.
String _tempIn(String folder, String nonce) =>
    '$folder/${FileSystemBackend.writeTempSuffix}fedcba9876543210$nonce';

void registerFileSystemFlushCallsTests() {
  for (final level in Durability.values) {
    group('at $level', () {
      late RecordingDisk disk;
      late FileSystemBackend backend;
      late List<String> drawn;
      setUp(() {
        disk = RecordingDisk();
        drawn = [];
        backend = fileSystemBackendWithSeams(
          '/store',
          os: disk,
          durability: level,
          ownerId: 'fedcba9876543210',
          tempName: _countingNonce(drawn),
        );
      });

      /// [folders] is the chain of the key: its folder, then each folder above
      /// it up to the bucket.
      Future<void> expectOneStoredWrite(
        Future<void> Function() act,
        String folders, {
        bool firstWrite = false,
      }) async {
        final from = drawn.length;
        await act();
        final name = level.name;
        // The nonces the act drew: the format mark's first when this is the
        // first write, then the body's and the sidecar's, in that order.
        final commit = drawn.sublist(from);
        expect(commit, hasLength(firstWrite ? 3 : 2));
        final body = _tempIn('/store/d', commit[commit.length - 2]);
        final sidecarTemp = _tempIn('/store/d', commit.last);
        // Every commit writes the body's temp and its sidecar: one flush
        // writes both temps, the sidecar's temp is renamed over the sidecar,
        // and its folder is flushed before the body is renamed over the key.
        // Then the chain of the key is flushed, whoever created its folders.
        // A first write writes the format mark before its object: the reserved
        // folder and the bucket are flushed, then each folder above the bucket
        // (here the root), then the mark's temp is flushed, renamed over the
        // mark, and the reserved folder is flushed.
        // The format mark's temp name is random, so the flush names it by pattern.
        const owner = '/store/.cellar/owners/fedcba9876543210';
        const ownerChain = '/store/.cellar/owners, /store/.cellar, /store';
        expect(disk.events, [
          if (firstWrite) ...[
            'flush $name files=[] folders=[/store/.cellar, /store]',
            'flush $name files=[] folders=[/]',
            // The owner file is flushed before the first temp, with its chain.
            'flush $name files=[$owner] folders=[$ownerChain]',
            matches(
              RegExp(
                '^flush $name files=\\[/store/\\.cellar/format\\.[0-9a-f]{32}'
                '\\.tmp\\] folders=\\[\\]\$',
              ),
            ),
            'rename /store/.cellar/format',
            'flush $name files=[] folders=[/store/.cellar]',
          ],
          'flush $name files=[$body, $sidecarTemp] folders=[]',
          'rename /store/d/k$sidecarSuffix',
          'flush $name files=[] folders=[/store/d]',
          'rename /store/d/k',
          'flush $name files=[] folders=[$folders]',
        ]);
      }

      test('write flushes the temp, renames, flushes the folders', () {
        return expectOneStoredWrite(
          () => backend.write('d/k', bytes('x')),
          '/store/d, /store',
          firstWrite: true,
        );
      });

      test('writeStream flushes the temp, renames, flushes the '
          'folders', () {
        return expectOneStoredWrite(
          () => backend.writeStream('d/k', oneChunk()),
          '/store/d, /store',
          firstWrite: true,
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

      test('a write into an existing folder flushes its whole chain', () async {
        await backend.write('d/other', bytes('x'));
        disk.events.clear();
        await backend.write('d/k', bytes('y'));
        expect(
          disk.events.last,
          'flush ${level.name} files=[] folders=[/store/d, /store]',
          reason: 'a folder that is found may never have been flushed',
        );
      });

      test(
        'a write with metadata flushes the sidecar and its folder after '
        'the sidecar rename, then the key\'s chain after the body rename',
        () async {
          const options = WriteOptions(contentType: 'a/a');
          await backend.write('d/k', bytes('x'), options);
          disk.events.clear();
          final from = drawn.length;
          await backend.write('d/k', bytes('y'), options);
          final commit = drawn.sublist(from);
          expect(commit, hasLength(2));
          final body = _tempIn('/store/d', commit[0]);
          final sidecarTemp = _tempIn('/store/d', commit[1]);
          final name = level.name;
          expect(disk.events, [
            'flush $name files=[$body, $sidecarTemp] folders=[]',
            'rename /store/d/k$sidecarSuffix',
            'flush $name files=[] folders=[/store/d]',
            'rename /store/d/k',
            'flush $name files=[] folders=[/store/d, /store]',
          ]);
        },
      );

      test('a move flushes the chain of the new key, writes its sidecar, '
          'renames the body, then flushes the chain and the old folder', () async {
        await backend.write('d/src', bytes('x'));
        await backend.write('e/other', bytes('y'));
        disk.events.clear();
        final from = drawn.length;
        await backend.capabilities.mover!.move('d/src', 'e/dst');
        final commit = drawn.sublist(from);
        expect(commit, hasLength(1), reason: 'a move writes one sidecar temp');
        final sidecarTemp = _tempIn('/store/e', commit.single);
        expect(disk.events, [
          // Before the rename, which removes the source's name: a cut must not
          // lose the only folder the body is in.
          'flush ${level.name} files=[] folders=[/store/e, /store]',
          'flush ${level.name} files=[$sidecarTemp] folders=[]',
          'rename /store/e/dst$sidecarSuffix',
          'flush ${level.name} files=[] folders=[/store/e]',
          'rename /store/e/dst',
          'flush ${level.name} files=[] folders=[/store/e, /store, /store/d]',
        ]);
      });

      test('a move of an object with damaged metadata flushes the old folder '
          'once more at strict, and never at relaxed', () async {
        await backend.write('d/src', bytes('x'));
        await backend.write('e/other', bytes('y'));
        Future<int> flushesOf(Future<void> move) async {
          disk.events.clear();
          await move;
          return disk.events.where((e) => e.startsWith('flush')).length;
        }

        final whole = await flushesOf(
          backend.capabilities.mover!.move('d/src', 'e/dst'),
        );
        await disk.writeFile('/store/e/dst$sidecarSuffix', bytes('{"conte'));
        final damaged = await flushesOf(
          backend.capabilities.mover!.move('e/dst', 'd/src'),
        );
        expect(whole, 4);
        expect(damaged, level == Durability.strict ? 5 : 4);
        if (level == Durability.strict) {
          expect(disk.events.last, 'flush strict files=[] folders=[/store/e]');
        }
      });

      test('a change of the metadata alone flushes the sidecar, renames it, '
          'then flushes the whole chain', () async {
        await backend.write('d/k', bytes('x'));
        disk.events.clear();
        final from = drawn.length;
        await backend.replaceMetadata('d/k', metadata: {'a': 'b'});
        final commit = drawn.sublist(from);
        expect(commit, hasLength(1), reason: 'the body is not written again');
        final sidecarTemp = _tempIn('/store/d', commit.single);
        expect(disk.events, [
          'flush ${level.name} files=[$sidecarTemp] folders=[]',
          'rename /store/d/k$sidecarSuffix',
          'flush ${level.name} files=[] folders=[/store/d, /store]',
        ]);
      });

      test('delete flushes the folder of the key', () async {
        await backend.write('d/k', bytes('x'));
        disk.events.clear();
        await backend.delete('d/k');
        // The body is removed and then its sidecar, and the key's folder is
        // flushed after each removal: one flush for each file the delete
        // removes (the body and its sidecar, every object having one).
        expect(disk.events, [
          'flush ${level.name} files=[] folders=[/store/d]',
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
        expect(disk.events, [
          // The name of the trash folder, only when this delete made it.
          'flush ${level.name} files=[] folders=[/store/.cellar]',
          // The rename of `a` into the trash, one call for the two folders
          // before the trash is emptied. In full at both levels, which is more
          // than a barrier disk needs: no crash state can show it, so this
          // count holds it.
          'flush strict files=[] folders=[/store/.cellar/trash, /store]',
          // The emptied trash, at the store's level.
          'flush ${level.name} files=[] folders=[/store/.cellar/trash]',
        ]);
        disk.events.clear();
        await backend.deletePrefix('b/');
        expect(disk.events, [
          // The rename of `b`, in full; the trash folder was there.
          'flush strict files=[] folders=[/store/.cellar/trash, /store]',
          // The emptied trash, at the store's level.
          'flush ${level.name} files=[] folders=[/store/.cellar/trash]',
        ]);
      });

      test('deletePrefix makes one full flush however many folders it takes, '
          'and so does a clear', () async {
        const renamed =
            'flush strict files=[] folders=[/store/.cellar/trash, /store]';
        final emptied =
            'flush ${level.name} files=[] folders=[/store/.cellar/trash]';
        Future<void> fill() async {
          for (var i = 0; i < 10; i++) {
            await backend.write('p$i/x', bytes('1'));
          }
          disk.events.clear();
        }

        await backend.write('q/x', bytes('1'));
        await backend.deletePrefix('q/');
        for (final prefix in ['p', '']) {
          await fill();
          await backend.deletePrefix(prefix);
          expect(disk.events, [renamed, emptied], reason: 'prefix "$prefix"');
        }
        await fill();
        await backend.capabilities.clearer!.clear();
        expect(disk.events.take(2), [renamed, emptied]);
        expect(disk.events.where((event) => event == renamed), hasLength(1));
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
        final drawnHere = <String>[];
        final b = fileSystemBackendWithSeams(
          '/store',
          os: failing,
          durability: level,
          ownerId: 'fedcba9876543210',
          tempName: _countingNonce(drawnHere),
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
        // The flush that failed named the body's temp and its sidecar, the two
        // names the write drew after the format mark: so the names are real.
        expect(drawnHere, hasLength(3));
        expect(failing.failedFiles, [
          _tempIn('/store/d', drawnHere[1]),
          _tempIn('/store/d', drawnHere[2]),
        ]);
        final leftover = [
          await for (final entry in failing.listFolder('/', recursive: true))
            if (entry.path.contains(FileSystemBackend.writeTempSuffix))
              entry.path,
        ];
        expect(leftover, isEmpty, reason: 'no write temp of the write stays');
        expect(await b.exists('d/k'), isFalse);
      });
    });
  }
}

class _FailingFlush extends VolatileFileSystem {
  int flushes = 0;
  List<String> failedFiles = const [];

  @override
  Future<void> flush({
    required List<String> files,
    required List<String> folders,
    required Durability level,
  }) async {
    if (!files.any(
      (file) => file.contains(FileSystemBackend.writeTempSuffix),
    )) {
      return super.flush(files: files, folders: folders, level: level);
    }
    flushes++;
    failedFiles = files;
    throw FileSystemException('flush failed', files.firstOrNull);
  }
}
