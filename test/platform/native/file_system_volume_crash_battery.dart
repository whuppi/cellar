/// A kill or a power cut at any step of a volume's delete, move or copy leaves
/// the old volume or the new one whole, never both names for one content and
/// never a mix, and the sweep at open empties the trash and the staging
/// folders.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:cellar/cellar.dart';
import 'package:cellar/src/backends/file_system/file_system_backend_native.dart';
import 'package:test/test.dart';

import '../../harness/volatile_file_system.dart';

const _root = '/store';

/// What the engine keeps in the volume: path below the volume, and content.
const _engine = {
  '/data': 'the engine rewrites this in place',
  '/sub/wal': 'and keeps a log beside it',
};

/// What every volume under [_root] holds in [disk], by key: its files, or no
/// entry for a key that has no incarnation.
Future<Map<String, Map<String, String>>> _volumes(
  VolatileFileSystem disk,
) async {
  final found = <String, Map<String, String>>{};
  Future<void> walk(String folder, String key) async {
    final children = [
      await for (final e in disk.listFolder(folder, recursive: false)) e,
    ];
    for (final child in children.where((e) => !e.isFile)) {
      final name = child.path.split('/').last;
      if (RegExp(r'^\.v[0-9a-f]{16}$').hasMatch(name)) {
        final files = <String, String>{};
        await for (final e in disk.listFolder(child.path, recursive: true)) {
          if (e.isFile) {
            files[e.path.substring(child.path.length)] = utf8.decode(
              await disk.readFile(e.path),
            );
          }
        }
        found[key] = files;
      } else {
        await walk(child.path, key.isEmpty ? name : '$key/$name');
      }
    }
  }

  const base = '$_root/.cellar/volumes';
  if (await disk.folderExists(base)) await walk(base, '');
  return found;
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
/// power cut could leave at each point; `returned` is true for the states
/// after [act] completed.
Future<void> _forEveryState({
  required Future<void> Function(FileSystemBackend backend) act,
  required Future<void> Function(VolatileFileSystem state, bool returned) check,
}) async {
  Future<(FileSystemBackend, VolatileFileSystem)> arranged() async {
    _clock = DateTime.utc(2026, 3, 1);
    final disk = VolatileFileSystem(now: () => _clock);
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
  for (final state in probe.crashStates()) {
    await check(state, true);
  }
  for (var kill = 1; kill <= points; kill++) {
    final (backend, disk) = await arranged();
    disk.failAt(kill);
    await expectLater(
      act(backend),
      throwsA(isA<SimulatedCrash>()),
      reason: 'act survived a kill at mutation $kill of $points',
    );
    for (final state in disk.crashStates()) {
      await check(state, false);
    }
  }
}

/// The disk's clock, which a test moves.
DateTime _clock = DateTime.utc(2026, 3, 1);

/// [state] after a reopen: the sweep ran, and left nothing in the trash at
/// once and nothing in the staging folder once a day had passed, and no volume
/// the state did not already have.
Future<void> _expectSweptAtOpen(VolatileFileSystem state) async {
  final volumes = await _volumes(state);
  final backend = fileSystemBackendWithSeams(_root, os: state);
  await backend.capabilities.leftovers!.sweep();
  expect([
    for (final path in await _leftovers(state))
      if (path.contains('/trash/')) path,
  ], isEmpty);
  _clock = _clock.add(const Duration(days: 2));
  await backend.capabilities.leftovers!.sweep();
  expect(await _leftovers(state), isEmpty);
  expect(await _volumes(state), volumes, reason: 'the sweep touched a volume');
}

void registerFileSystemVolumeCrashTests() {
  group('crashes during a volume operation', () {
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
          await _expectSweptAtOpen(state);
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
          await _expectSweptAtOpen(state);
        },
      );
      expect(seen, greaterThan(3));
    });

    test(
      'copyTo leaves the source whole and the copy whole or absent',
      () async {
        var seen = 0;
        await _forEveryState(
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
            await _expectSweptAtOpen(state);
          },
        );
        expect(seen, greaterThan(3));
      },
    );
  });
}
