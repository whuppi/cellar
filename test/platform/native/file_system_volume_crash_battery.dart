/// A kill or a power cut at any step of a volume's create, delete, move or copy
/// leaves the old volume or the new one whole, never both names for one content and
/// never a mix, and the sweep at open empties the trash and the staging
/// folders.
library;

import 'dart:convert';
import 'dart:io' show FileSystemException, OSError;
import 'dart:typed_data';

import 'package:cellar/cellar.dart';
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:test/test.dart';

import '../../harness/volatile_file_system.dart';

const _root = '/store';

/// A disk where a volume's folder cannot be renamed to another volume's place,
/// as between two filesystems.
final class _TwoFilesystems extends VolatileFileSystem {
  _TwoFilesystems({super.now});

  @override
  Future<void> renameFolder(String fromPath, String toPath) async {
    if (fromPath.contains('/volumes/') && toPath.contains('/volumes/')) {
      throw FileSystemException(
        'cross-device',
        fromPath,
        const OSError('Invalid cross-device link', 18),
      );
    }
    await super.renameFolder(fromPath, toPath);
  }
}

/// What the engine keeps in the volume: path below the volume, and content.
const _engine = {
  '/data': 'the engine rewrites this in place',
  '/sub/wal': 'and keeps a log beside it',
};

/// What every volume under [_root] holds in [disk], by key: the files of its
/// engine, or no entry for a key that has no volume. A folder named as a volume
/// is one by its marker alone.
Future<Map<String, Map<String, String>>> _volumes(
  VolatileFileSystem disk,
) async => (await _wrappers(disk)).volumes;

/// The volumes of [_volumes], the folders named as a volume that hold no
/// marker, and how many volumes have no folder for the engine.
Future<
  ({
    Map<String, Map<String, String>> volumes,
    List<String> unmarked,
    int withoutData,
  })
>
_wrappers(VolatileFileSystem disk) async {
  final found = <String, Map<String, String>>{};
  final unmarked = <String>[];
  var withoutData = 0;
  Future<void> walk(String folder, String key) async {
    final children = [
      await for (final e in disk.listFolder(folder, recursive: false)) e,
    ];
    for (final child in children.where((e) => !e.isFile)) {
      final name = child.path.split('/').last;
      if (RegExp(r'^\.v[0-9a-f]{16}$').hasMatch(name)) {
        if (!await disk.fileExists('${child.path}/made')) {
          unmarked.add(child.path);
          continue;
        }
        final data = '${child.path}/data';
        final files = <String, String>{};
        if (!await disk.folderExists(data)) {
          withoutData++;
        } else {
          await for (final e in disk.listFolder(data, recursive: true)) {
            if (e.isFile) {
              files[e.path.substring(data.length)] = utf8.decode(
                await disk.readFile(e.path),
              );
            }
          }
        }
        expect(found, isNot(contains(key)), reason: 'two volumes of one key');
        found[key] = files;
      } else {
        await walk(child.path, key.isEmpty ? name : '$key/$name');
      }
    }
  }

  const base = '$_root/.cellar/volumes';
  if (await disk.folderExists(base)) await walk(base, '');
  return (volumes: found, unmarked: unmarked, withoutData: withoutData);
}

Future<List<String>> _leftovers(VolatileFileSystem disk) async {
  final left = <String>[];
  for (final folder in ['$_root/.cellar/trash', '$_root/.cellar/staging']) {
    if (!await disk.folderExists(folder)) continue;
    await for (final e in disk.listFolder(folder, recursive: false)) {
      left.add(e.path);
    }
  }
  return left;
}

/// Makes a volume at `db/a` holding [_engine], durable.
Future<void> _arrange(
  FileSystemBackend backend,
  VolatileFileSystem disk,
) async {
  final volume =
      await backend.capabilities.volumes!.create('db/a') as VolumeDirectory;
  for (final entry in _engine.entries) {
    final path = '${volume.path}${entry.key}';
    await disk.createFolder(path.substring(0, path.lastIndexOf('/')));
    await disk.writeFile(path, Uint8List.fromList(utf8.encode(entry.value)));
  }
}

/// Runs [act] once on a disk to count its mutations, then once per mutation
/// with the process killed there, and hands [check] every disk state a
/// power cut could leave at each point, each different disk once; `returned` is true for the states
/// after [act] completed. A slice `(part, parts)` checks every state whose
/// number leaves the rest `part`, so a run with many states is several tests
/// that check each state once.
Future<void> _forEveryState({
  required Future<void> Function(FileSystemBackend backend) act,
  required Future<void> Function(VolatileFileSystem state, bool returned) check,
  bool crossDevice = false,
  (int, int) slice = (0, 1),
}) async {
  final (part, parts) = slice;
  var met = 0;
  Future<void> checkAll(List<VolatileFileSystem> states, bool returned) async {
    for (final state in states) {
      if (met++ % parts == part) await check(state, returned);
    }
  }

  Future<(FileSystemBackend, VolatileFileSystem)> arranged() async {
    _clock = DateTime.utc(2026, 3, 1);
    final disk = crossDevice
        ? _TwoFilesystems(now: () => _clock)
        : VolatileFileSystem(now: () => _clock);
    final backend = fileSystemBackendWithSeams(_root, os: disk);
    await _arrange(backend, disk);
    disk.settle();
    return (backend, disk);
  }

  final (probed, probe) = await arranged();
  final before = probe.mutations;
  await act(probed);
  final points = probe.mutations - before;
  expect(points, greaterThan(0));
  await checkAll(probe.differentCrashStates(), true);
  for (var kill = 1; kill <= points; kill++) {
    final (backend, disk) = await arranged();
    disk.failAt(kill);
    await expectLater(
      act(backend),
      throwsA(isA<SimulatedCrash>()),
      reason: 'act survived a kill at mutation $kill of $points',
    );
    await checkAll(disk.differentCrashStates(), false);
  }
}

/// The disk's clock, which a test moves.
DateTime _clock = DateTime.utc(2026, 3, 1);

/// [state], which holds [volumes], after a reopen: the sweep ran, and left
/// nothing in the trash at once and nothing in the staging folder once a day had
/// passed, and no volume the state did not already have. The store lists the volumes with a marker
/// and no other, no folder without one is left, and `create` answers a folder
/// that is there for each.
Future<void> _expectSweptAtOpen(
  VolatileFileSystem state,
  Map<String, Map<String, String>> volumes,
) async {
  final backend = fileSystemBackendWithSeams(_root, os: state);
  final host = backend.capabilities.volumes!;
  expect(await host.keys(''), volumes.keys.toList()..sort());
  await backend.capabilities.leftovers!.sweep();
  expect([
    for (final path in await _leftovers(state))
      if (path.contains('/trash/')) path,
  ], isEmpty);
  _clock = _clock.add(const Duration(days: 2));
  await backend.capabilities.leftovers!.sweep();
  expect(await _leftovers(state), isEmpty);
  for (final key in volumes.keys) {
    final volume = await host.create(key) as VolumeDirectory;
    expect(await state.folderExists(volume.path), isTrue);
  }
  final after = await _wrappers(state);
  expect(after.volumes, volumes, reason: 'the sweep touched a volume');
  expect(after.unmarked, isEmpty);
}

void registerFileSystemVolumeCrashTests() {
  group('crashes during a volume operation', () {
    test('create leaves a volume that has its folder, or none', () async {
      var unmarked = 0;
      var withoutData = 0;
      await _forEveryState(
        act: (b) => b.capabilities.volumes!.create('new/v'),
        check: (state, returned) async {
          final found = await _wrappers(state);
          unmarked += found.unmarked.length;
          withoutData += found.withoutData;
          expect(
            found.volumes,
            anyOf({'db/a': _engine}, {'db/a': _engine, 'new/v': isEmpty}),
          );
          if (returned) {
            expect(found.volumes, contains('new/v'));
            expect(found.withoutData, 0);
          }
          await _expectSweptAtOpen(state, found.volumes);
        },
      );
      expect(unmarked, greaterThan(0), reason: 'no cut before the marker');
      expect(withoutData, greaterThan(0), reason: 'no marker without data');
    });

    test('delete leaves the volume whole or gone', () async {
      var seen = 0;
      await _forEveryState(
        act: (b) => b.capabilities.volumes!.delete('db/a'),
        check: (state, returned) async {
          final volumes = await _volumes(state);
          seen++;
          expect(
            volumes,
            anyOf({'db/a': _engine}, isEmpty),
            reason: 'a volume that is neither whole nor gone',
          );
          if (returned) expect(volumes, isEmpty);
          await _expectSweptAtOpen(state, volumes);
        },
      );
      expect(seen, greaterThan(3));
    });

    test('moveTo leaves one volume whole, under one key', () async {
      var seen = 0;
      await _forEveryState(
        act: (b) => b.capabilities.volumes!.moveTo(
          'db/a',
          b.capabilities.volumes!,
          'other/b',
        ),
        check: (state, returned) async {
          final volumes = await _volumes(state);
          seen++;
          expect(
            volumes,
            anyOf({'db/a': _engine}, {'other/b': _engine}),
            reason: 'both names for one content, or none, or a mix',
          );
          if (returned) expect(volumes, {'other/b': _engine});
          await _expectSweptAtOpen(state, volumes);
        },
      );
      expect(seen, greaterThan(3));
    });

    for (var part = 0; part < 8; part++) {
      test('moveTo across two filesystems leaves the source whole, the '
          'destination whole, or both, part ${part + 1} of 8', () async {
        var seen = 0;
        await _forEveryState(
          crossDevice: true,
          slice: (part, 8),
          act: (b) => b.capabilities.volumes!.moveTo(
            'db/a',
            b.capabilities.volumes!,
            'other/b',
          ),
          check: (state, returned) async {
            final volumes = await _volumes(state);
            seen++;
            expect(
              volumes,
              anyOf({'db/a': _engine}, {'other/b': _engine}, {
                'db/a': _engine,
                'other/b': _engine,
              }),
              reason: 'no volume, or a mix',
            );
            if (returned) expect(volumes, {'other/b': _engine});
            await _expectSweptAtOpen(state, volumes);
          },
        );
        expect(seen, greaterThan(3));
      });
    }

    for (var part = 0; part < 4; part++) {
      test('copyTo leaves the source whole and the copy whole or absent, '
          'part ${part + 1} of 4', () async {
        var seen = 0;
        await _forEveryState(
          slice: (part, 4),
          act: (b) => b.capabilities.volumes!.copyTo(
            'db/a',
            b.capabilities.volumes!,
            'other/b',
          ),
          check: (state, returned) async {
            final volumes = await _volumes(state);
            seen++;
            expect(
              volumes,
              anyOf({'db/a': _engine}, {'db/a': _engine, 'other/b': _engine}),
              reason: 'a source that is not whole, or a copy that is a mix',
            );
            if (returned) expect(volumes, hasLength(2));
            await _expectSweptAtOpen(state, volumes);
          },
        );
        expect(seen, greaterThan(3));
      });
    }
  });
}
