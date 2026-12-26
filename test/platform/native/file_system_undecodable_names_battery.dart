/// Names that are no text: a Linux filesystem takes any bytes but `/` and zero
/// in a name, and a listing answers such a name with U+FFFD in place of the
/// bytes, so no path made from the listing reaches the file. cellar can see it
/// and not touch it: no call fails with an error that is not a [StorageError],
/// the file stays, and no copy of a volume leaves one out in silence.
///
/// The first group makes real names and is skipped, with the system's own
/// answer, where the system refuses them (macOS on APFS, Windows). The second
/// models such a name on the fake disk, on every system.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cellar/cellar.dart';
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:test/test.dart';

import '../../harness/temp_dir.dart';
import '../../harness/timeouts.dart';
import '../../harness/volatile_file_system.dart';

/// `bad`, then two bytes that no UTF-8 text holds.
const _badName = [0x62, 0x61, 0x64, 0xff, 0xfe];

/// The bytes of the path of the bad name in [folder].
Uint8List _rawIn(String folder) =>
    Uint8List.fromList([...utf8.encode('$folder/'), ..._badName]);

/// Why this system cannot make the name, or null when it can.
Future<String?> _refusal() async {
  final folder = await makeTempDir('undecodable_');
  try {
    File.fromRawPath(_rawIn(folder.path)).writeAsStringSync('x');
    final listed = folder.listSync().single.path;
    return File(listed).existsSync()
        ? 'this system changed the name to one that can be read: $listed'
        : null;
  } on FileSystemException catch (error) {
    return 'this system refuses a name of bytes that are no text: '
        '${error.osError}';
  } finally {
    folder.deleteSync(recursive: true);
  }
}

/// Runs [act], and fails on an error that is not a [StorageError].
Future<void> _typed(String what, Future<Object?> Function() act) async {
  try {
    await act();
  } on StorageError {
    // Typed: the caller can catch it.
  } catch (error) {
    fail('$what threw ${error.runtimeType}: $error');
  }
}

/// A disk that answers one file of a listing under a name no lookup finds, as
/// `dart:io` does on Linux for a name that is no text.
final class _BadNameDisk extends VolatileFileSystem {
  /// The path of the file as it is on the disk.
  String? hidden;

  @override
  Stream<FolderEntry> listFolder(String path, {required bool recursive}) =>
      super
          .listFolder(path, recursive: recursive)
          .map(
            (entry) => entry.path == hidden
                ? FolderEntry(
                    path: '${entry.path}\u{fffd}',
                    isFile: entry.isFile,
                  )
                : entry,
          );
}

void registerFileSystemUndecodableNamesTests() {
  group('a name that is no text, on the real disk', () {
    late Directory root;
    setUp(() async => root = await makeTempDir('undecodable_'));
    tearDown(() => root.delete(recursive: true));

    for (final folder in [
      '',
      'a',
      '.cellar',
      '.cellar/locks',
      '.cellar/owners',
      '.cellar/handles',
      '.cellar/staging',
      '.cellar/trash',
      '.cellar/volumes',
      '.cellar/volumes/k',
    ]) {
      for (final isFile in [true, false]) {
        test('${isFile ? 'a file' : 'a folder'} in "$folder" stays, and no '
            'call fails untyped', () async {
          if (await _refusal() case final reason?) {
            markTestSkipped(reason);
            return;
          }
          final parent = folder.isEmpty ? root.path : '${root.path}/$folder';
          Directory(parent).createSync(recursive: true);
          final raw = _rawIn(parent);
          if (isFile) {
            File.fromRawPath(raw).writeAsStringSync('mine');
          } else {
            Directory.fromRawPath(raw).createSync();
          }
          bool stands() => isFile
              ? File.fromRawPath(raw).existsSync()
              : Directory.fromRawPath(raw).existsSync();

          for (var i = 0; i < 2; i++) {
            final backend = FileSystemBackend(root.path);
            final host = backend.capabilities.volumes!;
            await _typed('write', () => backend.write('a/b', Uint8List(3)));
            await _typed('read', () => backend.read('a/b'));
            await _typed('walk', () => backend.walk('').toList());
            await _typed(
              'walk with info',
              () => backend.walk('', withInfo: true).toList(),
            );
            await _typed('create', () => host.create('k'));
            await _typed('keys', () => host.keys(''));
            await _typed('volume delete', () => host.delete('k'));
            await _typed(
              'sweep',
              () => backend.capabilities.leftovers!.sweep(
                deletionNow: DateTime.now().add(const Duration(days: 3)),
              ),
            );
            expect(stands(), isTrue, reason: 'round $i');
            await backend.dispose();
          }
          final backend = FileSystemBackend(root.path);
          await _typed('deletePrefix', () => backend.deletePrefix('a/'));
          await _typed('clear', () => backend.capabilities.clearer!.clear());
          await backend.dispose();
        }, timeout: t(20));
      }
    }

    test('a volume that holds one is moved and deleted whole, and a copy '
        'refuses rather than leave it out', () async {
      if (await _refusal() case final reason?) {
        markTestSkipped(reason);
        return;
      }
      final backend = FileSystemBackend(root.path);
      addTearDown(backend.dispose);
      final host = backend.capabilities.volumes!;
      final volume = await host.create('k') as VolumeDirectory;
      File('${volume.path}/f').writeAsStringSync('page');
      File.fromRawPath(_rawIn(volume.path)).writeAsStringSync('mine');

      await expectLater(
        host.copyTo('k', host, 'copy'),
        throwsA(isA<WriteError>().having((e) => e.key, 'key', 'k')),
      );
      expect(await host.keys(''), ['k']);

      await host.moveTo('k', host, 'moved');
      final moved = await host.create('moved') as VolumeDirectory;
      expect(File.fromRawPath(_rawIn(moved.path)).existsSync(), isTrue);

      await host.delete('moved');
      expect(Directory(moved.path).existsSync(), isFalse);
      expect(await host.keys(''), isEmpty);
    }, timeout: t(20));
  });

  group('a name that is no text, on the fake disk', () {
    late _BadNameDisk disk;
    late FileSystemBackend a;
    late FileSystemBackend b;

    setUp(() {
      disk = _BadNameDisk();
      a = fileSystemBackendWithSeams('/a', os: disk);
      b = fileSystemBackendWithSeams('/b', os: disk);
    });
    tearDown(() async {
      await a.dispose();
      await b.dispose();
    });

    Future<VolumeDirectory> arrange() async {
      final volume =
          await a.capabilities.volumes!.create('k') as VolumeDirectory;
      await disk.writeFile('${volume.path}/f', Uint8List(4));
      final hidden = '${volume.path}/sub/bad';
      await disk.createFolder('${volume.path}/sub');
      await disk.writeFile(hidden, Uint8List(4));
      disk.hidden = hidden;
      return volume;
    }

    test('a copy of a volume that holds one refuses, and leaves no '
        'copy', () async {
      final volume = await arrange();
      final from = a.capabilities.volumes!;
      final to = b.capabilities.volumes!;
      await expectLater(
        from.copyTo('k', to, 'copy'),
        throwsA(isA<WriteError>().having((e) => e.key, 'key', 'k')),
      );
      expect(await to.keys(''), isEmpty);
      expect(await disk.fileExists('${volume.path}/sub/bad'), isTrue);
    });

    test('a move of it to another filesystem refuses, and the volume stays '
        'whole', () async {
      final volume = await arrange();
      await disk.mount('/b');
      final from = a.capabilities.volumes!;
      final to = b.capabilities.volumes!;
      await expectLater(
        from.moveTo('k', to, 'moved'),
        throwsA(isA<WriteError>().having((e) => e.key, 'key', 'k')),
      );
      expect(await to.keys(''), isEmpty);
      expect(await from.keys(''), ['k']);
      expect(await disk.fileExists('${volume.path}/sub/bad'), isTrue);
      expect(await disk.fileExists('${volume.path}/f'), isTrue);
    });
  });
}
