/// The filesystem store's ladder over the volatile disk: the format mark file
/// (absent reads as version 1; the first write writes version 2), the
/// backup-exclusion takeover once per folder, and a store that already
/// carries the current mark runs no rung.
library;

import 'dart:convert';
import 'dart:io' show FileSystemException;
import 'dart:typed_data';

import 'package:cellar/src/backends/file_system/file_system_backend_native.dart';
import 'package:cellar/src/backends/file_system/format/file_system_steps.dart';
import 'package:cellar/src/core/cellar_version.dart';
import 'package:cellar/src/core/errors.dart' show IncompatibleStoreError;
import 'package:test/test.dart';

import '../../harness/volatile_file_system.dart';

const String _mark = '/store/.cellar/$formatMarkName';

Uint8List _bytes(int length) =>
    Uint8List.fromList([for (var i = 0; i < length; i++) i + 1]);

Future<Map<String, Object?>> _markOf(
  VolatileFileSystem disk,
  String path,
) async => (jsonDecode(utf8.decode(await disk.readFile(path))) as Map)
    .cast<String, Object?>();

final class _RefusesFormatDisk extends VolatileFileSystem {
  @override
  Future<void> writeFile(String path, Uint8List bytes) async {
    if (path.endsWith('/$formatMarkName')) {
      throw FileSystemException('no room for the mark', path);
    }
    return super.writeFile(path, bytes);
  }
}

void registerFileSystemMigrationsTests() {
  group('the filesystem schema ladder', () {
    tearDown(fileSystemSchemaRungLog.clear);

    test('its rungs cover every version to the current one with no gap', () {
      expect(fileSystemSchemaRungVersions.first, 1);
      expect(fileSystemSchemaRungVersions.last, fileSystemFormatVersion);
      for (var i = 1; i < fileSystemSchemaRungVersions.length; i++) {
        expect(
          fileSystemSchemaRungVersions[i],
          fileSystemSchemaRungVersions[i - 1] + 1,
          reason: 'no gap in the ladder',
        );
      }
    });

    test('G4/G7: a folder with no mark runs rung 2 once on open, a store '
        'with the current mark runs none, and a read-only open writes no '
        'file', () async {
      final disk = VolatileFileSystem();
      await disk.createFolder('/store');
      await disk.createFolder('/store/.cellar');
      final before = disk.mutations;
      final reader = fileSystemBackendWithSeams('/store', os: disk);
      fileSystemSchemaRungLog.clear();
      await reader.exists('probe');
      await reader.dispose();

      expect(fileSystemSchemaRungLog, ['to:2']);
      expect(disk.backupTakeOvers, ['/store']);
      expect(disk.mutations, before, reason: 'a read-only open writes nothing');
      expect(await disk.fileExists(_mark), isFalse);

      // The first write writes the current mark.
      final writer = fileSystemBackendWithSeams('/store', os: disk);
      await writer.write('k', _bytes(4));
      await writer.dispose();
      expect(await disk.fileExists(_mark), isTrue);
      expect(await _markOf(disk, _mark), {
        'v': 2,
        'born': 1,
        'writer': cellarVersion,
      });
      final takeOvers = disk.backupTakeOvers.length;

      // A later open finds the current mark and runs no rung.
      fileSystemSchemaRungLog.clear();
      final again = fileSystemBackendWithSeams('/store', os: disk);
      await again.exists('k');
      await again.dispose();
      expect(fileSystemSchemaRungLog, isEmpty);
      expect(disk.backupTakeOvers, hasLength(takeOvers));
    });

    test(
      'G7: a folder the first write creates gets mark 2 and runs no rung',
      () async {
        final disk = VolatileFileSystem();
        fileSystemSchemaRungLog.clear();
        final backend = fileSystemBackendWithSeams('/store', os: disk);
        await backend.write('k', _bytes(3));
        await backend.dispose();

        expect(fileSystemSchemaRungLog, isEmpty);
        expect(disk.backupTakeOvers, isEmpty);
        expect(await disk.fileExists(_mark), isTrue);
        expect(await _markOf(disk, _mark), {
          'v': 2,
          'born': 2,
          'writer': cellarVersion,
        });
      },
    );

    test('an absent or unparseable mark reads as 1 and the next write '
        'rewrites it', () async {
      final disk = VolatileFileSystem();
      await disk.createFolder('/store');
      await disk.createFolder('/store/.cellar');
      await disk.writeFile(_mark, Uint8List.fromList('{not json'.codeUnits));
      final os = disk;
      expect(await readFileSystemFormatVersion(os, '/store/.cellar'), 1);

      final backend = fileSystemBackendWithSeams('/store', os: disk);
      await backend.write('k', _bytes(3));
      await backend.dispose();
      expect(await _markOf(disk, _mark), {
        'v': 2,
        'born': 1,
        'writer': cellarVersion,
      });
      expect(
        await readFileSystemFormatVersion(os, '/store/.cellar'),
        fileSystemFormatVersion,
      );
    });

    test('a mark that cannot be written leaves write, read and delete '
        'working', () async {
      final disk = _RefusesFormatDisk();
      await disk.createFolder('/store');
      final backend = fileSystemBackendWithSeams('/store', os: disk);
      await backend.write('k', _bytes(3));
      expect(await backend.read('k'), _bytes(3));
      expect(await disk.fileExists(_mark), isFalse);
      await backend.delete('k');
      expect(await backend.exists('k'), isFalse);
      await backend.dispose();
    });

    test('a newer writer record is a hint: the store opens, onNotice tells '
        'once per open, and no write takes the newer record back', () async {
      final disk = VolatileFileSystem();
      await disk.createFolder('/store');
      await disk.createFolder('/store/.cellar');
      await disk.writeFile(
        _mark,
        Uint8List.fromList(
          utf8.encode(jsonEncode({'v': 2, 'writer': '9.0.0'})),
        ),
      );
      final firstNotices = <String>[];
      final first = fileSystemBackendWithSeams(
        '/store',
        os: disk,
        onNotice: firstNotices.add,
      );
      await first.exists('missing');
      await first.exists('missing');
      expect(firstNotices, [newerWriterNotice('9.0.0')]);
      await first.write('k', _bytes(3));
      expect(await first.read('k'), _bytes(3));
      await first.dispose();

      expect(await _markOf(disk, _mark), {'v': 2, 'writer': '9.0.0'});

      final secondNotices = <String>[];
      final second = fileSystemBackendWithSeams(
        '/store',
        os: disk,
        onNotice: secondNotices.add,
      );
      expect(await second.read('k'), _bytes(3));
      expect(secondNotices, [newerWriterNotice('9.0.0')]);
      await second.dispose();
    });

    test(
      'an older or absent writer is updated by a write, not by a read',
      () async {
        for (final mark in [
          {'v': 2, 'writer': '1.0.0'},
          {'v': 2},
        ]) {
          final disk = VolatileFileSystem();
          await disk.createFolder('/store');
          await disk.createFolder('/store/.cellar');
          await disk.writeFile(
            _mark,
            Uint8List.fromList(utf8.encode(jsonEncode(mark))),
          );
          final reader = fileSystemBackendWithSeams('/store', os: disk);
          await reader.exists('missing');
          await reader.dispose();
          expect(
            await _markOf(disk, _mark),
            mark,
            reason: 'a read writes nothing',
          );

          final writer = fileSystemBackendWithSeams('/store', os: disk);
          await writer.write('k', _bytes(3));
          await writer.dispose();
          expect(await _markOf(disk, _mark), {
            'v': 2,
            'born': 1,
            'writer': cellarVersion,
          });
        }
      },
    );

    test('a mark keeps its born and unknown fields on a rewrite', () async {
      final disk = VolatileFileSystem();
      await disk.createFolder('/store');
      await disk.createFolder('/store/.cellar');
      await disk.writeFile(
        _mark,
        Uint8List.fromList(
          utf8.encode(
            jsonEncode({
              'v': 2,
              'born': 1,
              'writer': '1.0.0',
              'future': 'keep',
            }),
          ),
        ),
      );
      final writer = fileSystemBackendWithSeams('/store', os: disk);
      await writer.write('k', _bytes(3));
      await writer.dispose();
      expect(await _markOf(disk, _mark), {
        'v': 2,
        'born': 1,
        'writer': cellarVersion,
        'future': 'keep',
      });
    });

    test('a mark of a newer version refuses the store, changes nothing, and '
        'clearing the bucket still works', () async {
      final disk = VolatileFileSystem();
      await disk.createFolder('/store');
      await disk.createFolder('/store/.cellar');
      await disk.writeFile(_mark, Uint8List.fromList(utf8.encode('{"v":3}')));
      await disk.writeFile('/store/k', _bytes(3));

      final backend = fileSystemBackendWithSeams('/store', os: disk);
      final refused = throwsA(
        isA<IncompatibleStoreError>()
            .having((e) => e.found, 'found', 3)
            .having((e) => e.opensOldest, 'opensOldest', 1)
            .having((e) => e.opensNewest, 'opensNewest', 2),
      );
      await expectLater(backend.exists('k'), refused);
      await expectLater(backend.read('k'), refused);
      await expectLater(backend.write('k', _bytes(3)), refused);
      await expectLater(backend.listPage('', limit: 10), refused);

      // Nothing changed.
      expect(await _markOf(disk, _mark), {'v': 3});
      expect(await disk.readFile('/store/k'), _bytes(3));

      // clearBucket goes through the clearer capability and still works.
      await backend.capabilities.clearer!.clear();
      expect(await disk.fileExists('/store/k'), isFalse);
      expect(await _markOf(disk, _mark), {
        'v': 2,
        'born': 2,
        'writer': cellarVersion,
      });

      // The cleared store takes this build's format.
      await backend.write('k', _bytes(4));
      expect(await backend.read('k'), _bytes(4));
      await backend.dispose();
    });

    test('a failed removal of cellar\'s own exclusion is named and retried '
        'by the next operation and open', () async {
      final disk = VolatileFileSystem();
      await disk.createFolder('/store');
      disk.backupRemovalFailure = FileSystemException(
        'removexattr refused',
        '/store',
      );
      final notices = <String>[];
      final first = fileSystemBackendWithSeams(
        '/store',
        os: disk,
        onNotice: notices.add,
      );
      await first.exists('probe');
      expect(notices, hasLength(1));
      expect(notices.single, contains('could not return the bucket at /store'));
      expect(notices.single, contains('removexattr refused'));
      expect(disk.backupRemovals, 1);
      expect(await disk.fileExists(_mark), isFalse);

      // The same instance retries and succeeds on its next operation.
      disk.backupRemovalFailure = null;
      await first.write('k', _bytes(3));
      expect(disk.backupRemovals, 2);
      expect(notices, hasLength(1));
      expect(await disk.fileExists(_mark), isTrue);
      await first.dispose();

      final second = fileSystemBackendWithSeams(
        '/store',
        os: disk,
        onNotice: notices.add,
      );
      await second.exists('k');
      expect(disk.backupRemovals, 3);
      expect(notices, hasLength(1));
      await second.dispose();
    });

    test('a failed takeover is named, leaves the store unmarked, and the '
        'next open retries it', () async {
      final disk = VolatileFileSystem();
      await disk.createFolder('/store');
      disk.backupTakeOverFailure = FileSystemException(
        'setxattr refused',
        '/store',
      );
      final notices = <String>[];
      final first = fileSystemBackendWithSeams(
        '/store',
        os: disk,
        onNotice: notices.add,
      );
      await first.write('k', _bytes(3));
      expect(notices, hasLength(1));
      expect(
        notices.single,
        contains('could not take over the backup exclusion at /store'),
      );
      expect(disk.backupTakeOvers, isEmpty);
      expect(await disk.fileExists(_mark), isFalse);
      await first.dispose();

      disk.backupTakeOverFailure = null;
      final second = fileSystemBackendWithSeams(
        '/store',
        os: disk,
        onNotice: notices.add,
      );
      await second.exists('k');
      expect(disk.backupTakeOvers, ['/store']);
      expect(notices, hasLength(1));
      await second.dispose();
    });
  });
}
