/// A volume that holds a link: a copy of it, and a move of it to another
/// filesystem, refuse with an error that names the link, and the volume stays
/// whole. A move within one filesystem renames the folder and takes the link
/// along, and a delete never follows one.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:cellar/backend.dart' show VolumeHost;
import 'package:cellar/cellar.dart';
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/platform/linux/linux_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/platform/windows/windows_file_system_os.dart';
import 'package:test/test.dart';

import '../../harness/host_win32_calls.dart';
import '../../harness/temp_dir.dart';
import '../../harness/timeouts.dart';
import '../../harness/volatile_file_system.dart';

/// Refuses a rename between two volumes, as between two filesystems.
mixin _TwoFilesystems on FileSystemOs {
  @override
  Future<void> renameFolder(String fromPath, String toPath) async {
    if (fromPath.contains('/volumes/') && toPath.contains('/volumes/')) {
      throw FileSystemException(
        'cross-device',
        fromPath,
        OSError('Not the same device', Platform.isWindows ? 17 : 18),
      );
    }
    await super.renameFolder(fromPath, toPath);
  }
}

final class _PosixTwo extends LinuxFileSystemOs with _TwoFilesystems {}

final class _WindowsTwo extends WindowsFileSystemOs with _TwoFilesystems {
  _WindowsTwo() : super(calls: hostWin32Calls());
}

FileSystemOs _twoFilesystems() =>
    Platform.isWindows ? _WindowsTwo() : _PosixTwo();

/// A refusal of `k` whose cause names [link].
Matcher _refusal(String link) => throwsA(
  isA<WriteError>()
      .having((e) => e.key, 'key', 'k')
      .having((e) => '${e.cause}', 'cause', contains(link)),
);

/// Makes the link [path] to [target], or answers why this system refuses it.
typedef _MakeLink = String? Function(String path, String target);

String? _symbolicLink(String path, String target) {
  try {
    Link(path).createSync(target);
    return null;
  } on FileSystemException catch (error) {
    return 'this system refuses a symbolic link here: ${error.osError}';
  }
}

String? _junction(String path, String target) {
  // `mklink` reads a `/` as the start of a switch.
  final [link, folder] = [
    for (final name in [path, target]) name.replaceAll('/', r'\'),
  ];
  final made = Process.runSync('cmd', ['/c', 'mklink', '/J', link, folder]);
  return made.exitCode == 0
      ? null
      : 'this system refuses a junction here: ${made.stderr}';
}

void registerFileSystemVolumeLinksTests() {
  group('a volume that holds a link, on the real disk', () {
    late Directory root;
    late Directory outside;

    setUp(() async {
      root = await makeTempDir('volume_links_');
      outside = Directory('${root.path}/outside')..createSync();
      File('${outside.path}/theirs').writeAsStringSync('theirs');
    });
    tearDown(() => root.delete(recursive: true));

    final sep = Platform.pathSeparator;
    // Where the link lies below the volume's folder, and what it points at.
    final cases = <String, (_MakeLink, String, String Function(String))>{
      'a link to a file': (
        _symbolicLink,
        'link',
        (volume) => '${outside.path}${sep}theirs',
      ),
      'a link to a folder': (_symbolicLink, 'link', (_) => outside.path),
      'a link to nothing': (
        _symbolicLink,
        'link',
        (_) => '${outside.path}${sep}none',
      ),
      'a link into the volume itself, in a folder of it': (
        _symbolicLink,
        'sub${sep}link',
        (volume) => '$volume${sep}page',
      ),
      if (Platform.isWindows)
        'a junction': (_junction, 'link', (_) => outside.path),
    };

    for (final MapEntry(key: name, value: (make, at, target))
        in cases.entries) {
      /// The volume `k` on [backend] with a page and the link, or null where
      /// this system refuses the link.
      Future<VolumeDirectory?> arrange(FileSystemBackend backend) async {
        final volume =
            await backend.capabilities.volumes!.create('k') as VolumeDirectory;
        File('${volume.path}${sep}page').writeAsStringSync('page');
        Directory('${volume.path}${sep}sub').createSync();
        final refused = make('${volume.path}$sep$at', target(volume.path));
        if (refused != null) {
          markTestSkipped(refused);
          return null;
        }
        return volume;
      }

      void expectWhole(VolumeDirectory volume) {
        expect(File('${volume.path}${sep}page').readAsStringSync(), 'page');
        expect(
          FileSystemEntity.typeSync(
            '${volume.path}$sep$at',
            followLinks: false,
          ),
          FileSystemEntityType.link,
        );
      }

      test('$name: a copy refuses and names it, and nothing is left', () async {
        final backend = FileSystemBackend('${root.path}/a');
        addTearDown(backend.dispose);
        final host = backend.capabilities.volumes!;
        final volume = await arrange(backend);
        if (volume == null) return;

        await expectLater(
          host.copyTo('k', host, 'copy'),
          _refusal('${volume.path}$sep$at'),
        );

        expect(await host.keys(''), ['k']);
        expectWhole(volume);
        final staging = Directory('${root.path}/a/.cellar/staging');
        expect(!staging.existsSync() || staging.listSync().isEmpty, isTrue);
      }, timeout: t(20));

      test('$name: a move to another filesystem refuses and names it, and the '
          'volume stays', () async {
        final a = fileSystemBackendWithSeams(
          '${root.path}/a',
          os: _twoFilesystems(),
        );
        final b = fileSystemBackendWithSeams(
          '${root.path}/b',
          os: _twoFilesystems(),
        );
        addTearDown(a.dispose);
        addTearDown(b.dispose);
        final from = a.capabilities.volumes!;
        final to = b.capabilities.volumes!;
        final volume = await arrange(a);
        if (volume == null) return;

        await expectLater(
          from.moveTo('k', to, 'moved'),
          _refusal('${volume.path}$sep$at'),
        );

        expect(await from.keys(''), ['k']);
        expect(await to.keys(''), isEmpty);
        expectWhole(volume);
        expect(
          Directory('${root.path}/b/.cellar/volumes').listSync(),
          isEmpty,
          reason: 'a folder of the key was left at the destination',
        );
      }, timeout: t(20));

      test('$name: a move within one filesystem takes it along, and a delete '
          'does not follow it', () async {
        final backend = FileSystemBackend('${root.path}/a');
        addTearDown(backend.dispose);
        final host = backend.capabilities.volumes!;
        if (await arrange(backend) == null) return;

        await host.moveTo('k', host, 'moved');
        final moved = await host.create('moved') as VolumeDirectory;
        expectWhole(moved);

        await host.delete('moved');
        expect(Directory(moved.path).existsSync(), isFalse);
        expect(
          File('${outside.path}${sep}theirs').readAsStringSync(),
          'theirs',
        );
      }, timeout: t(20));
    }

    test(
      'a named pipe in a volume fails a copy at once, and is not read',
      () async {
        final backend = FileSystemBackend('${root.path}/a');
        addTearDown(backend.dispose);
        final host = backend.capabilities.volumes!;
        final volume = await host.create('k') as VolumeDirectory;
        final made = Process.runSync('mkfifo', ['${volume.path}/pipe']);
        expect(made.exitCode, 0, reason: '${made.stderr}');

        await expectLater(
          host.copyTo('k', host, 'copy').timeout(const Duration(seconds: 3)),
          _refusal('${volume.path}/pipe'),
        );
        expect(await host.keys(''), ['k']);
      },
      skip: Platform.isWindows ? 'Windows has no pipe in a folder' : false,
    );
  });

  group('a volume that holds a link, on the fake disk', () {
    late VolatileFileSystem disk;
    late FileSystemBackend a;
    late FileSystemBackend b;
    late VolumeHost from;
    late VolumeHost to;
    late VolumeDirectory volume;

    setUp(() async {
      disk = VolatileFileSystem();
      a = fileSystemBackendWithSeams('/a', os: disk);
      b = fileSystemBackendWithSeams('/b', os: disk);
      from = a.capabilities.volumes!;
      to = b.capabilities.volumes!;
      volume = await from.create('k') as VolumeDirectory;
      await disk.writeFile('${volume.path}/page', Uint8List(4));
    });
    tearDown(() async {
      await a.dispose();
      await b.dispose();
    });

    test('a copy and a move to another device refuse and name it', () async {
      await disk.mount('/b');
      final link = '${volume.path}/sub/link';
      disk.links.add(link);
      await expectLater(from.copyTo('k', to, 'copy'), _refusal(link));
      await expectLater(from.moveTo('k', to, 'moved'), _refusal(link));
      expect(await from.keys(''), ['k']);
      expect(await to.keys(''), isEmpty);
      expect(disk.links, {link});
      expect(await disk.fileExists('${volume.path}/page'), isTrue);
    });

    test('a link beside the engine\'s folder refuses a copy too', () async {
      final link = '${volume.path}-link';
      disk.links.add(link);
      await expectLater(from.copyTo('k', to, 'copy'), _refusal(link));
    });

    test('a link an engine makes while the copy runs refuses it', () async {
      final link = '${volume.path}/late';
      disk.onCopyFile = (_, _) async => disk.links.add(link);
      await expectLater(from.copyTo('k', to, 'copy'), _refusal(link));
      expect(await to.keys(''), isEmpty);
    });

    test('a move within one device takes it along, and the listings do not '
        'show it', () async {
      disk.links.add('${volume.path}/link');
      expect(await from.size('k'), 4);
      await from.moveTo('k', from, 'moved');
      final moved = await from.create('moved') as VolumeDirectory;
      expect(disk.links, {'${moved.path}/link'});
      await from.delete('moved');
      expect(disk.links, isEmpty);
    });
  });
}
