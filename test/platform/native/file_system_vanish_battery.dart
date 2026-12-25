/// What another instance may remove while this one walks, copies, counts or
/// deletes: a folder that is gone lists as empty, a copy that loses an entry
/// is not committed, and a step that finds its entry gone is done, never a
/// failure and never a kept name.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:cellar/cellar.dart';
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart'
    as native;
import 'package:cellar/src/backends/file_system/format/file_system_names_rung.dart';
import 'package:cellar/src/backends/file_system/os/platform/linux/linux_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/platform/windows/windows_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/shared/dart_io/dart_io_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/spec_checked_os.dart';
import 'package:test/test.dart';
import 'package:cellar/src/backends/file_system/store/commit_gate.dart'
    show mayChangeForTesting;

import '../../harness/host_win32_calls.dart';
import '../../harness/temp_dir.dart';
import '../../harness/timeouts.dart';
import '../../harness/volatile_file_system.dart';

Uint8List _bytes(int length) => Uint8List.fromList(List.filled(length, 7));

String _lastSegment(String path) => path.split(RegExp(r'[/\\]')).last;

void registerFileSystemVanishTests() {
  group('an entry another instance removes while this one reads', () {
    test('a folder removed between two levels of a walk: its siblings are '
        'still listed', () async {
      final root = await makeTempDir('cellar_vanish_walk_');
      try {
        for (var k = 0; k < 12; k++) {
          await File('${root.path}/d$k/f').create(recursive: true);
        }
        final DartIoFileSystemOs os = Platform.isWindows
            ? WindowsFileSystemOs(calls: hostWin32Calls())
            : LinuxFileSystemOs();
        os.beforeChildListing = (path) async {
          if (_lastSegment(path) == 'd3') {
            await Directory(path).delete(recursive: true);
          }
        };
        final files = [
          for (final entry
              in await os.listFolder(root.path, recursive: true).toList())
            if (entry.isFile) entry.path,
        ];
        // The system's recursive listing may deliver d3's file before the
        // removal lands, so d3's own file is optional; every sibling is not.
        final siblings = files.where((path) => !path.contains('/d3/'));
        expect(siblings, hasLength(11));
        expect(files.length, lessThanOrEqualTo(12));
      } finally {
        await root.delete(recursive: true);
      }
    });

    test('two instances on one disk: an open beside deletes of emptied folders '
        'never fails', () async {
      final root = await makeTempDir('cellar_vanish_probe_');
      try {
        final writer = native.FileSystemBackend(root.path);
        final failures = <String>[];
        for (var round = 0; round < 30; round++) {
          for (var k = 0; k < 12; k++) {
            await writer.write('d$k/e/f', _bytes(3));
          }
          final opened = native.FileSystemBackend(root.path);
          final reading = () async {
            try {
              await opened.read('d0/e/f');
            } on ObjectNotFoundError {
              // Deleted by the other instance: an answer, not a failure.
            } catch (error) {
              failures.add('$error');
            }
          }();
          final deleting = () async {
            for (var k = 11; k >= 0; k--) {
              await writer.deletePrefix('d$k/');
            }
          }();
          await Future.wait([reading, deleting]);
          await opened.dispose();
        }
        await writer.dispose();
        expect(failures, isEmpty);
      } finally {
        await root.delete(recursive: true);
      }
    }, timeout: t(60));

    test('a delete whose folder another instance removes just before the flush '
        'is flushed without it', () async {
      final disk = VolatileFileSystem();
      final backend = native.fileSystemBackendWithSeams('/store', os: disk);
      await backend.write('k/x', _bytes(4));
      disk.beforeFlush = (path) async {
        if (path == '/store/k' && await disk.folderExists(path)) {
          await disk.deleteFolder(path, recursive: true);
        }
      };
      await backend.delete('k/x');
      expect(await backend.head('k/x'), isNull);
    });

    test('a write whose blocking folder loses an empty subfolder between its '
        'listing and its delete is committed', () async {
      final disk = VolatileFileSystem();
      final backend = native.fileSystemBackendWithSeams('/store', os: disk);
      await disk.createFolder('/store/k/s');
      disk.afterList = (path) async {
        // Only the listing the commit makes: the names rung counts the same
        // folder first, and the removal there would change nothing.
        if (path == '/store/k/s' &&
            StackTrace.current.toString().contains('_removeEmptyFolders')) {
          await disk.deleteFolder(path, recursive: false);
        }
      };
      await backend.write('k', _bytes(4));
      expect((await backend.read('k')).length, 4);
    });

    test('a names rung that lists a folder which vanished says so', () async {
      final disk = VolatileFileSystem();
      await disk.createFolder('/store');
      await disk.createFolder('/store/Photos');
      await disk.writeFile('/store/Photos/IMG_1.JPG', _bytes(3));
      disk.beforeList = (path) async {
        if (path == '/store/Photos' && await disk.folderExists(path)) {
          await disk.deleteFolder(path, recursive: true);
        }
      };
      final rung = FileSystemNamesRung(
        os: SpecCheckedFileSystemOs(disk, base: '/store'),
        folder: '/store',
        durability: Durability.relaxed,
      );
      await rung.renameAll(
        mayChangeForTesting(SpecCheckedFileSystemOs(disk, base: '/store')),
      );
      expect(rung.vanished, isTrue);
    });

    test(
      'a kept name removed after its folder was listed is not kept',
      () async {
        final disk = VolatileFileSystem();
        await disk.createFolder('/store');
        await disk.writeFile('/store/aA', _bytes(3));
        disk.afterList = (path) async {
          if (path == '/store') await disk.deleteFile('/store/aA');
        };
        final rung = FileSystemNamesRung(
          os: SpecCheckedFileSystemOs(disk, base: '/store'),
          folder: '/store',
          durability: Durability.relaxed,
        );
        final kept = await rung.keptNames();
        expect(kept.values, isNot(contains('/store/aA')));
      },
    );

    test('a body removed before its rename is done, not a failure', () async {
      final disk = VolatileFileSystem();
      await disk.createFolder('/store');
      await disk.writeFile('/store/aA', _bytes(3));
      disk.beforeRename = (path) async {
        if (path == '/store/aA') await disk.deleteFile(path);
      };
      final rung = FileSystemNamesRung(
        os: SpecCheckedFileSystemOs(disk, base: '/store'),
        folder: '/store',
        durability: Durability.relaxed,
      );
      await rung.renameAll(
        mayChangeForTesting(SpecCheckedFileSystemOs(disk, base: '/store')),
      );
      expect(rung.failures, 0);
    });

    test('a copy whose source loses an empty folder while it is copied is not '
        'committed', () async {
      final disk = VolatileFileSystem();
      final a = native.fileSystemBackendWithSeams('/a', os: disk);
      final b = native.fileSystemBackendWithSeams('/b', os: disk);
      final volume =
          await a.capabilities.volumes!.create('db/v') as VolumeDirectory;
      await disk.writeFile('${volume.path}/f', _bytes(4));
      await disk.createFolder('${volume.path}/sub');
      // The first descent is the copy's look at the source, the second is the
      // copy's own listing: the folder goes between the two.
      var descents = 0;
      disk.beforeDescend = (path) async {
        if (_lastSegment(path) == 'sub' && ++descents == 2) {
          await disk.deleteFolder(path, recursive: false);
        }
      };
      await expectLater(
        a.capabilities.volumes!.copyTo('db/v', b.capabilities.volumes!, 'db/v'),
        throwsA(isA<VolumeInUseError>()),
      );
      expect(await b.capabilities.volumes!.keys('db/'), isEmpty);
    });

    test('a file the copy meets gone is a copy not committed, not a raw '
        'failure', () async {
      final disk = VolatileFileSystem();
      final a = native.fileSystemBackendWithSeams('/a', os: disk);
      final b = native.fileSystemBackendWithSeams('/b', os: disk);
      final volume =
          await a.capabilities.volumes!.create('db/v') as VolumeDirectory;
      await disk.writeFile('${volume.path}/f', _bytes(4));
      // The first listing of the source is the copy's look at it, the second
      // is the copy's own; the file goes between that and its copy. A copy
      // lists the volume's folder, which holds the engine's.
      final wrapper = volume.path.substring(0, volume.path.lastIndexOf('/'));
      var listings = 0;
      disk.afterList = (path) async {
        if (path == wrapper && ++listings == 2) {
          await disk.deleteFile('${volume.path}/f');
        }
      };
      await expectLater(
        a.capabilities.volumes!.copyTo('db/v', b.capabilities.volumes!, 'db/v'),
        throwsA(isA<VolumeInUseError>()),
      );
      expect(await b.capabilities.volumes!.keys('db/'), isEmpty);
    });

    test('a file another instance removes between the check and the delete is '
        'gone, not a failure', () async {
      final root = await makeTempDir('cellar_vanish_delete_');
      try {
        final file = File('${root.path}/x')..writeAsBytesSync([1]);
        final DartIoFileSystemOs os = Platform.isWindows
            ? WindowsFileSystemOs(calls: hostWin32Calls())
            : LinuxFileSystemOs();
        os.beforeDelete = (path) async => File(path).deleteSync();
        await os.deleteFile(file.path);
        expect(file.existsSync(), isFalse);
      } finally {
        await root.delete(recursive: true);
      }
    });

    test('a plain folder whose rename is refused is not gone: its names stay '
        'and the refusal counts', () async {
      final disk = VolatileFileSystem();
      await disk.createFolder('/store');
      await disk.createFolder('/store/Photos');
      await disk.writeFile('/store/Photos/IMG_1.JPG', _bytes(3));
      disk.refuseRename(
        '/store/Photos',
        FileSystemException('Permission denied', '/store/Photos'),
      );
      final rung = FileSystemNamesRung(
        os: SpecCheckedFileSystemOs(disk, base: '/store'),
        folder: '/store',
        durability: Durability.relaxed,
      );
      await rung.renameAll(
        mayChangeForTesting(SpecCheckedFileSystemOs(disk, base: '/store')),
      );
      expect(rung.failures, greaterThan(0));
      expect(await disk.folderExists('/store/Photos'), isTrue);
      expect(await disk.fileExists('/store/Photos/IMG_1.JPG'), isTrue);
    });

    test('a normal pass over plain names meets no vanish, and a second pass '
        'renames nothing', () async {
      final disk = VolatileFileSystem();
      await disk.createFolder('/store');
      await disk.createFolder('/store/Photos');
      await disk.writeFile('/store/Photos/IMG_1.JPG', _bytes(3));
      await disk.writeFile('/store/aA', _bytes(3));
      final os = SpecCheckedFileSystemOs(disk, base: '/store');
      final first = FileSystemNamesRung(
        os: os,
        folder: '/store',
        durability: Durability.relaxed,
      );
      expect(await first.renameAll(mayChangeForTesting(os)), greaterThan(0));
      expect(first.vanished, isFalse);
      final second = FileSystemNamesRung(
        os: os,
        folder: '/store',
        durability: Durability.relaxed,
      );
      expect(await second.renameAll(mayChangeForTesting(os)), 0);
      expect(second.vanished, isFalse);
    });

    test(
      'an unreadable folder in the middle of a recursive listing ends the '
      'listing with its error',
      skip: Platform.isWindows
          ? 'the test takes a folder away from its reader with chmod'
          : false,
      () async {
        final root = await makeTempDir('cellar_vanish_unreadable_');
        final locked = '${root.path}/d2';
        try {
          for (var k = 0; k < 5; k++) {
            await File('${root.path}/d$k/f').create(recursive: true);
          }
          Process.runSync('chmod', ['000', locked]);
          final os = LinuxFileSystemOs();
          await expectLater(
            os.listFolder(root.path, recursive: true).toList(),
            throwsA(isA<FileSystemException>()),
          );
        } finally {
          Process.runSync('chmod', ['755', locked]);
          await root.delete(recursive: true);
        }
      },
    );
  });

  group('a walk that loses folders at several depths', () {
    test(
      'every folder that stays is listed, and every removed one is not',
      () async {
        final root = await makeTempDir('cellar_vanish_depths_');
        try {
          for (var k = 0; k < 12; k++) {
            await File('${root.path}/d$k/f').create(recursive: true);
          }
          await File('${root.path}/d1/s/f').create(recursive: true);
          await File('${root.path}/d7/s/t/f').create(recursive: true);
          const gone = ['/d3', '/d1/s', '/d7/s/t'];
          final DartIoFileSystemOs os = Platform.isWindows
              ? WindowsFileSystemOs(calls: hostWin32Calls())
              : LinuxFileSystemOs();
          os.beforeChildListing = (path) async {
            final name = path.replaceAll(r'\', '/');
            if (gone.any(name.endsWith)) {
              await Directory(path).delete(recursive: true);
            }
          };
          final files = [
            for (final entry
                in await os.listFolder(root.path, recursive: true).toList())
              if (entry.isFile)
                entry.path.replaceAll(r'\', '/').substring(root.path.length),
          ];
          // Every file outside the removed folders is listed, once; a removed
          // folder's own files may or may not be delivered, but never twice.
          final stayed = [
            for (var k = 0; k < 12; k++)
              if (k != 3) '/d$k/f',
          ];
          expect(files.toSet().containsAll(stayed), isTrue);
          expect(files.toSet(), hasLength(files.length));
          expect(
            files.every(
              (p) =>
                  stayed.contains(p) ||
                  p == '/d1/s/f' ||
                  p == '/d7/s/t/f' ||
                  p == '/d3/f',
            ),
            isTrue,
          );
          for (final gone in ['d3', 'd1/s', 'd7/s/t']) {
            expect(Directory('${root.path}/$gone').existsSync(), isFalse);
          }
        } finally {
          await root.delete(recursive: true);
        }
      },
    );
  });
}
