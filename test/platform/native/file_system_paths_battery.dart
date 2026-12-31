/// Holds the one parent and the one name of the file-system backend's paths: a
/// root is its own parent, and a drive is a root.
library;

import 'dart:io' show FileSystemException;
import 'dart:typed_data';

import 'package:cellar/backend.dart' hide FileSystemBackend;
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:cellar/src/backends/file_system/file_system_paths.dart';
import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/platform/linux/linux_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/platform/windows/windows_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/spec_checked_os.dart';
import 'package:cellar/src/format/record_check.dart' show FormatSpecViolation;
import 'package:cellar/src/testing/kit/list_all.dart';
import 'package:test/test.dart';

import '../../harness/host_win32_calls.dart';
import '../../harness/volatile_file_system.dart';

/// A port whose listing is the given entries, whatever folder is asked.
final class _Listing implements FileSystemOs {
  _Listing(this._entries);

  final List<FolderEntry> _entries;

  @override
  Stream<FolderEntry> listFolder(String path, {required bool recursive}) =>
      Stream.fromIterable(_entries);

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName}');
}

/// Registers the path tests.
void registerFileSystemPathsTests() {
  group('the port says whether it drops trailing dots', () {
    test(
      'POSIX and the default fake keep them; the Windows port drops them',
      () {
        expect(LinuxFileSystemOs().dropsTrailingDots, isFalse);
        expect(VolatileFileSystem().dropsTrailingDots, isFalse);
        expect(
          WindowsFileSystemOs(calls: hostWin32Calls()).dropsTrailingDots,
          isTrue,
        );
      },
    );

    test('the fake can be set to drop them', () {
      final disk = VolatileFileSystem()..dropsTrailingDots = true;
      expect(disk.dropsTrailingDots, isTrue);
    });
  });

  group('the folders above a path', () {
    test('a POSIX path walks up to its root, once each', () {
      expect(foldersAbove('/store/x'), ['/store', '/']);
      expect(foldersAbove('/'), isEmpty);
    });

    test('a drive path walks up to its drive, once each', () {
      expect(foldersAbove('C:/store/x'), ['C:/store', 'C:']);
      expect(foldersAbove('C:'), isEmpty);
    });

    test('a relative name has no folder above it', () {
      expect(foldersAbove('store'), isEmpty);
    });
  });

  group('the parent and the name of a path', () {
    test('a name lies in the folder before its last slash', () {
      expect(parentOf('/store/a/b'), '/store/a');
      expect(nameOf('/store/a/b'), 'b');
      expect(parentOf('store/b'), 'store');
      expect(nameOf('store/b'), 'b');
    });

    test('a drive path lies in its drive', () {
      expect(parentOf('C:/x'), 'C:');
      expect(nameOf('C:/x'), 'x');
    });

    test('a drive and a share are roots, their own parents', () {
      expect(parentOf('C:'), 'C:');
      expect(parentOf('/'), '/');
      expect(parentOf('/x'), '/');
    });

    test(
      'a name with no slash lies in the empty folder, and is its own name',
      () {
        expect(parentOf('name'), '');
        expect(nameOf('name'), 'name');
      },
    );

    test('a backslash is a character of a name', () {
      expect(parentOf(r'store\a'), '');
      expect(nameOf(r'store\a'), r'store\a');
    });
  });

  group('the base form, on POSIX', () {
    String posix(String given) => baseForm(given, windows: false, cwd: '/cwd');

    test('trailing, doubled and dot separators go; a root stays', () {
      expect(posix('/store'), '/store');
      expect(posix('/store/'), '/store');
      expect(posix('/store//x/./y'), '/store/x/y');
      expect(posix('/'), '/');
      expect(posix('//'), '/');
    });

    test('a relative path is made absolute from the working folder', () {
      expect(posix('store/'), '/cwd/store');
    });

    test('.. stays, and a backslash is a character of a name', () {
      expect(posix('/store/../x'), '/store/../x');
      expect(posix(r'/a\b'), r'/a\b');
    });
  });

  group('the base form, on Windows', () {
    String windows(String given) =>
        baseForm(given, windows: true, cwd: 'C:/cwd');

    test('a backslash path and a slash path are the same form', () {
      expect(windows(r'C:\a\b\'), 'C:/a/b');
      expect(windows('C:/a'), 'C:/a');
      expect(windows(r'C:\'), 'C:/');
      expect(windows(r'a\b'), 'C:/cwd/a/b');
    });

    test('the long forms lose their prefix', () {
      expect(windows(r'\\?\C:\a'), 'C:/a');
      expect(windows(r'\\?\UNC\s\x\y'), '//s/x/y');
      expect(windows(r'\\s\x\y'), '//s/x/y');
    });

    test('the port itself gives the same form', () {
      final os = WindowsFileSystemOs(calls: hostWin32Calls());
      expect(os.baseOf(r'C:\a\b\'), 'C:/a/b');
      expect(os.baseOf(r'\\?\UNC\s\x\y'), '//s/x/y');
    });
  });

  group('the listing form, on Windows', () {
    test('a listing is always asked with the long-path prefix', () {
      expect(listingPath('C:/x'), r'\\?\C:\x');
      expect(listingPath('C:/'), r'\\?\C:\');
      expect(listingPath('//s/x'), r'\\?\UNC\s\x');
      expect(listingPath(r'\\?\C:\x'), r'\\?\C:\x');
    });

    test(
      'a listing path has its dots and empty names resolved, as the API needs',
      () {
        expect(listingPath('C:/a/../b'), r'\\?\C:\b');
        expect(listingPath('C:/a/./b//c'), r'\\?\C:\a\b\c');
        expect(listingPath('C:/../b'), r'\\?\C:\b');
        expect(listingPath('//s/x/../y'), r'\\?\UNC\s\x\y');
      },
    );

    test(
      'an entry comes back in cellar form, and a foreign one is refused',
      () {
        expect(listedFormsOf('C:/x')(r'\\?\C:\x\a'), 'C:/x/a');
        expect(listedFormsOf('C:/x')(r'\\?\C:\x\a\b'), 'C:/x/a/b');
        expect(listedFormsOf('C:/')(r'\\?\C:\'), 'C:/');
        expect(listedFormsOf('//s/x')(r'\\?\UNC\s\x\a'), '//s/x/a');
        expect(
          () => listedFormsOf('C:/x')(r'\\?\C:\xy\a'),
          throwsA(isA<StateError>()),
        );
        expect(
          () => listedFormsOf('C:/x')(r'\\?\C:\other\a'),
          throwsA(isA<StateError>()),
        );
      },
    );
  });

  group('the Windows-style fake', () {
    test(
      'a notice names the base folder in the system form, backslashes',
      () async {
        final disk = VolatileFileSystem(windowsStyle: true)
          ..lockSupported = false;
        final base = disk.baseOf(r'C:\Users\x\store');
        await disk.createFolder(base);
        final notes = <String>[];
        final backend = fileSystemBackendWithSeams(
          base,
          os: disk,
          onNotice: (notice) => notes.add(notice.message),
        );
        try {
          await backend.write('k', Uint8List.fromList([1]));
        } finally {
          await backend.dispose();
        }
        expect(notes, isNotEmpty);
        expect(notes.single, contains(r'C:\Users\x\store'));
        expect(notes.single, isNot(contains('C:/Users/x/store')));
      },
    );

    test('a failing listing names the folder with a trailing \\* in the long form, '
        'and the shipped cut gives the folder back', () async {
      final disk = VolatileFileSystem(windowsStyle: true);
      final base = disk.baseOf(r'C:\Users\x\store');
      await disk.createFolder(base);
      disk.throwOnRead(base, FileSystemException('Access is denied', base));
      final error = await disk
          .listFolder(base, recursive: false)
          .toList()
          .then<Object?>((_) => null, onError: (Object e) => e);
      expect(error, isA<FileSystemException>());
      final path = (error! as FileSystemException).path!;
      expect(path, r'\\?\C:\Users\x\store\*');
      expect(
        WindowsFileSystemOs(calls: hostWin32Calls()).folderOfListingError(path),
        base,
      );
    });

    test('a store on C:\\Users\\x\\store keeps the cellar form and answers in backslashes', () async {
      final disk = VolatileFileSystem(windowsStyle: true);
      final base = disk.baseOf(r'C:\Users\x\store');
      expect(base, 'C:/Users/x/store');
      expect(disk.systemPath(base), r'C:\Users\x\store');
      await disk.createFolder(base);
      final backend = fileSystemBackendWithSeams(base, os: disk);
      try {
        await backend.write('k', Uint8List.fromList([7]));
        expect(await backend.read('k'), [7]);
        expect(
          [for (final info in await listAll(backend, '')) info.key],
          ['k'],
        );
      } finally {
        await backend.dispose();
      }
      final listed = [
        for (final entry
            in await disk.listFolder(base, recursive: true).toList())
          entry.path,
      ];
      expect(listed, everyElement(startsWith('C:/Users/x/store/')));
      expect(listed, isNotEmpty);
    });
  });

  group('two spellings of one store', () {
    test('on a disk that keeps case, the two spellings are two stores and the '
        'volume moves between them', () async {
      final disk = VolatileFileSystem();
      await disk.createFolder('/store');
      await disk.createFolder('/Store');
      const wait = Duration(milliseconds: 200);
      final a = fileSystemBackendWithSeams('/store', os: disk, lockWait: wait);
      final b = fileSystemBackendWithSeams('/Store', os: disk, lockWait: wait);
      try {
        final from = a.capabilities.volumes!;
        final volume = await from.create('v') as VolumeDirectory;
        await disk.writeFile('${volume.path}/x', Uint8List.fromList([1]));
        await from.moveTo('v', b.capabilities.volumes!, 'w');
        expect(await b.capabilities.volumes!.keys(''), ['w']);
        final under = [
          for (final entry
              in await disk.listFolder('/Store', recursive: true).toList())
            entry.path,
        ];
        expect(
          under.where((p) => p.startsWith('/Store/.cellar/volumes/w/')),
          isNotEmpty,
          reason: 'the volume is not under /Store',
        );
      } finally {
        await a.dispose();
        await b.dispose();
      }
    });

    test('a volume moves between them under one lock on the folder', () async {
      final disk = VolatileFileSystem(foldsCase: true);
      await disk.createFolder('/store');
      const wait = Duration(milliseconds: 200);
      final a = fileSystemBackendWithSeams('/store', os: disk, lockWait: wait);
      final b = fileSystemBackendWithSeams('/Store', os: disk, lockWait: wait);
      try {
        final from = a.capabilities.volumes!;
        final volume = await from.create('v') as VolumeDirectory;
        await disk.writeFile('${volume.path}/x', Uint8List.fromList([1]));
        await from.moveTo('v', b.capabilities.volumes!, 'w');
        expect(await b.capabilities.volumes!.keys(''), ['w']);
      } finally {
        await a.dispose();
        await b.dispose();
      }
    });
  });

  group('one store under four spellings of its base', () {
    test(
      'a trailing, doubled, dot or relative base reads the same store',
      () async {
        final disk = VolatileFileSystem();
        await disk.createFolder('/store');
        final writer = fileSystemBackendWithSeams('/store/', os: disk);
        try {
          await writer.write('k', Uint8List.fromList([7]));
        } finally {
          await writer.dispose();
        }
        for (final given in ['/store', '/store//', '/store/./', 'store']) {
          final reader = fileSystemBackendWithSeams(given, os: disk);
          try {
            expect(await reader.read('k'), [7], reason: 'base $given');
          } finally {
            await reader.dispose();
          }
        }
      },
    );
  });

  group('the door checks what a listing gives', () {
    Future<List<FolderEntry>> listing(List<FolderEntry> given) =>
        SpecCheckedFileSystemOs(
          _Listing(given),
          base: '/store',
        ).listFolder('/store', recursive: true).toList();

    test('a listed name below the folder passes through', () async {
      expect(
        await listing([const FolderEntry(path: '/store/a/b', isFile: true)]),
        hasLength(1),
      );
    });

    test('a listed name outside the folder is a spec violation', () async {
      await expectLater(
        listing([const FolderEntry(path: '/elsewhere/a', isFile: true)]),
        throwsA(isA<FormatSpecViolation>()),
      );
    });

    test('a listed name with an empty part is a spec violation', () async {
      await expectLater(
        listing([const FolderEntry(path: '/store/a//b', isFile: true)]),
        throwsA(isA<FormatSpecViolation>()),
      );
    });
  });

  group('a stranger file whose name holds a backslash', () {
    test('is listed under its own name, never as a key of a folder', () async {
      final disk = VolatileFileSystem();
      await disk.createFolder('/store');
      await disk.writeFile('/store/foo\\a', Uint8List.fromList([1]));
      disk.settle();
      final backend = fileSystemBackendWithSeams('/store', os: disk);
      try {
        final keys = await listAll(backend, '');
        expect(keys, isNot(contains('foo/a')));
        await expectLater(
          backend.read('foo/a'),
          throwsA(isA<ObjectNotFoundError>()),
        );
      } finally {
        await backend.dispose();
      }
    });
  });
}
