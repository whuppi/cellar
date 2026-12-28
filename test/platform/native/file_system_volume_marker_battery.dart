/// What makes a folder a volume on the filesystem: the file `made` that cellar
/// writes last beside the engine's folder, never the folder's name. A folder an
/// engine makes again at an old path is not a volume, and the sweep at open
/// removes it.
library;

import 'dart:convert';
import 'dart:io' show FileSystemException, OSError;
import 'dart:typed_data';

import 'package:cellar/backend.dart' show VolumeHost;
import 'package:cellar/cellar.dart';
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:test/test.dart';

import '../../harness/hold.dart';
import '../../harness/step_log.dart';
import '../../harness/timeouts.dart';
import '../../harness/volatile_file_system.dart';

const _root = '/store';
const _volumesFolder = '$_root/.cellar/volumes';
const _bound = Duration(seconds: 10);
const _tries = 100;

Uint8List _bytes(String text) => Uint8List.fromList(utf8.encode(text));

/// A disk that holds a call that makes a folder, refuses a rename as Windows
/// does while a file is open, and refuses one between two volumes as two
/// filesystems do.
final class _Disk extends VolatileFileSystem {
  _Disk({super.now});

  Hold? holdCreate;
  Hold? holdMarker;
  bool crossDevice = false;

  /// Folders that hold an open file: a rename or a removal of one fails.
  final Set<String> inUse = {};

  @override
  Future<List<String>> createFolder(String path) async {
    final held = holdCreate;
    if (held != null && held.matches(path)) {
      holdCreate = null;
      await held.arrive();
    }
    return super.createFolder(path);
  }

  @override
  Future<void> writeFile(String path, Uint8List bytes) async {
    await super.writeFile(path, bytes);
    final held = holdMarker;
    if (held != null && path.endsWith('/made')) {
      holdMarker = null;
      await held.arrive();
    }
  }

  void _refuseInUse(String path) {
    if (inUse.any((folder) => '$folder/'.startsWith('$path/'))) {
      throw FileSystemException('in use', path, const OSError('in use', 32));
    }
  }

  @override
  Future<void> deleteFolder(String path, {required bool recursive}) async {
    _refuseInUse(path);
    await super.deleteFolder(path, recursive: recursive);
  }

  @override
  Future<void> renameFolder(String fromPath, String toPath) async {
    _refuseInUse(fromPath);
    if (crossDevice &&
        fromPath.contains('/volumes/') &&
        toPath.contains('/volumes/')) {
      throw FileSystemException(
        'cross-device',
        fromPath,
        const OSError('Invalid cross-device link', 18),
      );
    }
    await super.renameFolder(fromPath, toPath);
  }
}

String _wrapperOf(VolumeDirectory volume) =>
    volume.path.substring(0, volume.path.lastIndexOf('/'));

Future<List<String>> _under(VolatileFileSystem disk, String folder) async =>
    await disk.folderExists(folder)
    ? [
        await for (final e in disk.listFolder(folder, recursive: false))
          e.path.split('/').last,
      ]
    : const [];

/// What an engine that is still open on [path] does: makes its folder again
/// and a file in it.
Future<void> _engineMakesAgain(VolatileFileSystem disk, String path) async {
  await disk.createFolder(path);
  await disk.writeFile('$path/journal', _bytes('stale'));
}

void registerFileSystemVolumeMarkerTests() {
  late DateTime clock;
  late _Disk disk;
  late FileSystemBackend backend;
  late VolumeHost host;

  setUp(() {
    clock = DateTime.utc(2026, 3, 1);
    disk = _Disk(now: () => clock);
    backend = fileSystemBackendWithSeams(_root, os: disk);
    host = backend.capabilities.volumes!;
  });
  tearDown(() => backend.dispose());

  Future<VolumeDirectory> create(String key) async =>
      await host.create(key) as VolumeDirectory;

  group('what makes a folder a volume', () {
    test('the engine\'s folder is data, beside the file made that cellar '
        'wrote', () async {
      final volume = await create('db/a');

      expect(
        volume.path,
        matches('^$_volumesFolder/db/a/\\.v[0-9a-f]{16}/data\$'),
      );
      expect(await disk.folderExists(volume.path), isTrue);
      expect(await _under(disk, volume.path), isEmpty);
      final wrapper = _wrapperOf(volume);
      expect((await _under(disk, wrapper))..sort(), ['data', 'made']);
      expect(utf8.decode(await disk.readFile('$wrapper/made')), '1\n');
    });

    test('size counts what the engine keeps and what lies beside its folder, '
        'and leaves out the marker alone', () async {
      final volume = await create('k');
      expect(await host.size('k'), 0);
      await disk.writeFile('${volume.path}/made', _bytes('12345'));
      await disk.writeFile('${volume.path}-lock', _bytes('123'));
      expect(await host.size('k'), 8);
    });

    test('presence is the whole test: a marker with no bytes, or with other '
        'ones, is a marker', () async {
      final volume = await create('k');
      for (final content in ['', '2\nmore\n']) {
        await disk.writeFile('${_wrapperOf(volume)}/made', _bytes(content));
        expect(await host.keys(''), ['k']);
        expect(await host.create('k'), volume);
      }
    });

    test('a folder named made is no marker', () async {
      await disk.createFolder('$_volumesFolder/k/.v0000000000000001/made');
      expect(await host.keys(''), isEmpty);
    });

    test('an engine that removes the folder it was given has an empty volume: '
        'create makes the folder again in the same place', () async {
      final volume = await create('k');
      await disk.writeFile('${volume.path}/f', _bytes('x'));
      await disk.deleteFolder(volume.path, recursive: true);

      expect(await host.keys(''), ['k']);
      expect(await host.size('k'), 0);
      expect(await host.create('k'), volume);
      expect(await disk.folderExists(volume.path), isTrue);
      expect(await _under(disk, volume.path), isEmpty);
    });

    test('a volume whose engine removed its folder can be copied, moved and '
        'deleted', () async {
      final volume = await create('k');
      await disk.deleteFolder(volume.path, recursive: true);
      await host.copyTo('k', host, 'copy');
      await host.moveTo('k', host, 'moved');
      expect(await host.keys(''), ['copy', 'moved']);
      for (final key in ['copy', 'moved']) {
        expect(await disk.folderExists((await create(key)).path), isTrue);
        await host.delete(key);
      }
      expect(await host.keys(''), isEmpty);
    });

    for (final (name, crossing, move) in [
      ('a copy', false, false),
      ('a move within a filesystem', false, true),
      ('a move across two filesystems', true, true),
    ]) {
      test('$name carries the marker and whatever lies beside the engine\'s '
          'folder', () async {
        disk.crossDevice = crossing;
        final volume = await create('src');
        await disk.writeFile('${volume.path}/f', _bytes('x'));
        await disk.writeFile('${_wrapperOf(volume)}/.later', _bytes('y'));

        await (move ? host.moveTo : host.copyTo)('src', host, 'dst');

        final made = await create('dst');
        final wrapper = _wrapperOf(made);
        expect((await _under(disk, wrapper))..sort(), [
          '.later',
          'data',
          'made',
        ]);
        expect(utf8.decode(await disk.readFile('$wrapper/made')), '1\n');
        expect(await _under(disk, made.path), ['f']);
        expect(await host.keys(''), move ? ['dst'] : ['dst', 'src']);
      });
    }
  });

  group('a folder an engine makes again at its old path', () {
    for (final (name, leave) in <(String, Future<void> Function(String))>[
      ('a delete', (key) => host.delete(key)),
      ('a move away', (key) => host.moveTo(key, host, 'gone/$key')),
    ]) {
      test('after $name is not listed and has no size', () async {
        var listed = 0;
        for (var i = 0; i < _tries; i++) {
          final old = await create('k$i');
          await leave('k$i');
          await _engineMakesAgain(disk, old.path);
          if ((await host.keys('k$i')).contains('k$i')) listed++;
          expect(await host.size('k$i'), isNull);
        }
        expect(listed, 0, reason: 'of $_tries');
      }, timeout: t(60));

      test('after $name does not refuse a move onto the key', () async {
        var refused = 0;
        for (var i = 0; i < _tries; i++) {
          final old = await create('k$i');
          await leave('k$i');
          await _engineMakesAgain(disk, old.path);
          await create('src$i');
          try {
            await host.moveTo('src$i', host, 'k$i');
          } on KeyConflictError {
            refused++;
          }
        }
        expect(refused, 0, reason: 'of $_tries');
      }, timeout: t(60));

      test('after $name does not hide the volume that is there now, and a '
          'delete leaves no folder of the key', () async {
        var hidden = 0;
        for (var i = 0; i < _tries; i++) {
          final old = await create('k$i');
          await leave('k$i');
          final live = await create('k$i');
          await disk.writeFile('${live.path}/f', _bytes('live'));
          await _engineMakesAgain(disk, old.path);
          if (await host.create('k$i') != live) hidden++;
          expect(await host.size('k$i'), 4);
          await host.delete('k$i');
          expect(await disk.folderExists('$_volumesFolder/k$i'), isFalse);
        }
        expect(hidden, 0, reason: 'of $_tries');
      }, timeout: t(60));
    }

    test('and holds a file open in does not stop a delete of the live volume '
        'where the system refuses the rename', () async {
      // The old folder sorts before the live one in some rounds and after it
      // in others.
      for (var i = 0; i < 20; i++) {
        final old = await create('k');
        await host.delete('k');
        final live = await create('k');
        await _engineMakesAgain(disk, old.path);
        disk.inUse.add(old.path);

        await host.delete('k');

        expect(await host.keys(''), isEmpty);
        expect(await disk.folderExists(live.path), isFalse);
        expect(await disk.folderExists(old.path), isTrue);
        disk.inUse.clear();
      }
    });

    test('does not let a refused delete change anything', () async {
      for (var i = 0; i < 20; i++) {
        final old = await create('k$i');
        await host.delete('k$i');
        final live = await create('k$i');
        await _engineMakesAgain(disk, old.path);
        disk.inUse.add(live.path);

        await expectLater(host.delete('k$i'), throwsA(isA<VolumeInUseError>()));

        expect(await host.create('k$i'), live);
        expect(await disk.fileExists('${old.path}/journal'), isTrue);
      }
    });
  });

  group('the sweep of folders that are no volume', () {
    /// A volume `live` with a file, and an old folder of `x/y` made again.
    Future<({VolumeDirectory live, String stale})> arrange() async {
      final live = await create('live');
      await disk.writeFile('${live.path}/f', _bytes('live'));
      final old = await create('x/y');
      await host.delete('x/y');
      await _engineMakesAgain(disk, old.path);
      return (live: live, stale: old.path);
    }

    /// Opens the store once more, with the open's sweep.
    Future<FileSystemBackend> reopen() async {
      final again = fileSystemBackendWithSeams(_root, os: disk);
      addTearDown(again.dispose);
      await again.exists('nothing');
      return again;
    }

    test('an open removes it with the folders of its key, and never a '
        'volume', () async {
      final (:live, :stale) = await arrange();
      expect(await disk.folderExists(stale), isTrue);

      final again = await reopen();

      expect(await _under(disk, _volumesFolder), ['live']);
      expect(await again.capabilities.volumes!.create('live'), live);
      expect(await again.capabilities.volumes!.size('live'), 4);
    });

    for (final (what, folders, files, goes) in [
      ('nothing', <String>[], <String>[], true),
      ('an empty data', ['data'], <String>[], true),
      ('a data the engine wrote in', ['data/sub'], ['data/sub/f'], true),
      ('a file beside data', ['data'], ['data-lock'], false),
      ('a folder beside data', ['data', 'other'], <String>[], false),
      ('a file alone', <String>[], ['f'], false),
      ('a file named data', <String>[], ['data'], false),
    ]) {
      test('one that holds $what ${goes ? 'goes' : 'stays whole'}, at an open '
          'and at a delete of its key', () async {
        const wrapper = '$_volumesFolder/k/.v0000000000000001';
        Future<void> put() async {
          await disk.createFolder(wrapper);
          for (final folder in folders) {
            await disk.createFolder('$wrapper/$folder');
          }
          for (final file in files) {
            await disk.writeFile('$wrapper/$file', _bytes('x'));
          }
        }

        Future<void> check() async {
          expect(await disk.folderExists(wrapper), !goes);
          if (goes) return;
          for (final folder in folders) {
            expect(await disk.folderExists('$wrapper/$folder'), isTrue);
          }
          for (final file in files) {
            expect(await disk.readFile('$wrapper/$file'), _bytes('x'));
          }
        }

        await create('live');
        await put();
        await reopen();
        await check();
        await put();
        await host.create('k');
        await host.delete('k');
        await check();
        expect(await host.keys(''), ['live']);
      });
    }

    test('it keeps a key\'s folder that still holds a volume, or another '
        'key\'s', () async {
      final (live: _, :stale) = await arrange();
      final below = await create('x/y/z');

      await reopen();

      expect(await disk.folderExists(stale), isFalse);
      expect(await _under(disk, '$_volumesFolder/x/y'), ['z']);
      expect(await disk.folderExists(below.path), isTrue);
    });

    test('while another instance holds the volume lock it stays, and the '
        'open does not wait', () async {
      final (live: _, :stale) = await arrange();
      final lock = await disk.lockFile('$_root/.cellar/locks/10');

      await reopen().boundedStep(_bound, 'the open finishes');
      expect(await disk.folderExists(stale), isTrue);

      await lock.release();
      await reopen();
      expect(await disk.folderExists(stale), isFalse);
    });

    test('a create in flight in another instance keeps its folder', () async {
      await create('live');
      final hold = disk.holdMarker = Hold();
      final making = host.create('new');
      await hold.reached.boundedStep(_bound, 'the create reaches its hold');

      await reopen().boundedStep(_bound, 'the open finishes');
      hold.release();

      final made = await making as VolumeDirectory;
      expect(await disk.folderExists(made.path), isTrue);
      expect(await host.keys(''), ['live', 'new']);
    });

    test('a sweep during a run leaves it to the next open', () async {
      final (live: _, :stale) = await arrange();
      clock = clock.add(const Duration(days: 3));
      await backend.capabilities.leftovers!.sweep(deletionNow: clock);
      expect(await disk.folderExists(stale), isTrue);
    });

    test('an engine that holds a file open in it leaves it for a later open, '
        'and the open works', () async {
      final (live: _, :stale) = await arrange();
      disk.inUse.add(stale);
      final again = await reopen();
      expect(await disk.folderExists(stale), isTrue);
      expect(await again.capabilities.volumes!.keys(''), ['live']);
      disk.inUse.clear();
      await reopen();
      expect(await disk.folderExists(stale), isFalse);
    });

    test('with no file locks it goes only once a deletion time says that '
        'nothing in it changed for 24 hours', () async {
      final (live: live, :stale) = await arrange();
      disk.lockSupported = false;
      final again = await reopen();
      expect(await disk.folderExists(stale), isTrue, reason: 'at the open');
      final sweeper = again.capabilities.leftovers!;

      await sweeper.sweep();
      expect(await disk.folderExists(stale), isTrue, reason: 'with no time');

      clock = clock.add(const Duration(hours: 20));
      await disk.writeFile('$stale/journal', _bytes('still open'));
      clock = clock.add(const Duration(hours: 23));
      await sweeper.sweep(deletionNow: clock);
      expect(
        await disk.folderExists(stale),
        isTrue,
        reason: 'a file in it changed 23 hours ago',
      );

      clock = clock.add(const Duration(hours: 2));
      await sweeper.sweep(deletionNow: clock);
      expect(await _under(disk, _volumesFolder), ['live']);
      expect(await disk.fileExists('${live.path}/f'), isTrue);
    });
  });

  group('two instances that create one key at once', () {
    late FileSystemBackend other;
    late VolumeHost otherHost;

    setUp(() {
      other = fileSystemBackendWithSeams(_root, os: disk);
      otherHost = other.capabilities.volumes!;
      addTearDown(other.dispose);
    });

    test('with file locks make one volume and answer it both', () async {
      for (var i = 0; i < _tries; i++) {
        final answers = await Future.wait([
          host.create('k$i'),
          otherHost.create('k$i'),
        ]);
        expect(answers[0], answers[1]);
        expect(await _under(disk, '$_volumesFolder/k$i'), hasLength(1));
      }
    }, timeout: t(60));

    test('with no file locks answer one volume both, when each wrote its '
        'marker before the other looked again', () async {
      disk.lockSupported = false;
      for (var i = 0; i < 20; i++) {
        final beforeFolder = disk.holdCreate = Hold(
          (path) => path.contains('/volumes/k$i/'),
        );
        final first = host.create('k$i');
        await beforeFolder.reached.boundedStep(_bound, 'the first found none');
        final afterMarker = disk.holdMarker = Hold();
        final second = otherHost.create('k$i');
        await afterMarker.reached.boundedStep(_bound, 'the second wrote its');
        beforeFolder.release();
        final answer = await first;
        afterMarker.release();
        expect(await second, answer);
        expect(await _under(disk, '$_volumesFolder/k$i'), hasLength(2));
      }
    });

    test('with no file locks can answer two paths, and every later call then '
        'names one of them', () async {
      // The one that finds no volume, and makes its own after the other call
      // has answered. This is the limit, not a promise: only a lock closes it.
      disk.lockSupported = false;
      var apart = 0;
      for (var i = 0; i < 40; i++) {
        final hold = disk.holdCreate = Hold(
          (path) => path.contains('/volumes/k$i/'),
        );
        final late = host.create('k$i');
        await hold.reached.boundedStep(_bound, 'the late call found none');
        final early = await otherHost.create('k$i');
        hold.release();
        final answers = {early, await late};
        final now = await host.create('k$i');
        expect(answers, contains(now));
        expect(await late, now, reason: 'the last to answer names the volume');
        expect(await otherHost.create('k$i'), now);
        if (answers.length == 2) apart++;
      }
      expect(apart, greaterThan(0), reason: 'the limit was not reached');
    });
  });
}
