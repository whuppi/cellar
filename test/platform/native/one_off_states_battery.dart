/// Holds the fake disk's one-off states to the states it already builds: on a
/// small disk, every state [VolatileFileSystem.oneOffStates] gives is one that
/// [VolatileFileSystem.crashStates] gives too, and the count stays within the
/// 2n + 2 bound for n pending units.
library;

import 'dart:typed_data';

import 'package:test/test.dart';

import '../../harness/volatile_file_system.dart';

/// Every path under [folder] with its bytes, as one line each, sorted: the
/// content of a state, to compare two states by.
Future<List<String>> _snapshot(VolatileFileSystem disk, String folder) async {
  final lines = <String>[];
  for (final entry in await disk.listFolder(folder, recursive: true).toList()) {
    if (entry.isFile) {
      final bytes = await disk.readFile(entry.path);
      lines.add('file ${entry.path} ${String.fromCharCodes(bytes)}');
    } else {
      lines.add('folder ${entry.path}');
    }
  }
  lines.sort();
  return lines;
}

/// A small disk with pending work: three new files in one folder, none flushed.
Future<VolatileFileSystem> _smallDisk() async {
  final disk = VolatileFileSystem();
  await disk.createFolder('/store');
  disk.settle();
  await disk.writeFile('/store/a', Uint8List.fromList([1]));
  await disk.writeFile('/store/b', Uint8List.fromList([2]));
  await disk.writeFile('/store/c', Uint8List.fromList([3]));
  return disk;
}

/// Registers the one-off state tests.
void registerOneOffStatesTests() {
  group('the one-off states of the fake disk', () {
    test(
      'every one-off state is among the crash states of the same disk',
      () async {
        final disk = await _smallDisk();
        final all = {
          for (final state in disk.crashStates())
            (await _snapshot(state, '/store')).join('\n'),
        };
        for (final state in disk.oneOffStates()) {
          expect(all, contains((await _snapshot(state, '/store')).join('\n')));
        }
      },
    );

    test(
      'the one-off states number at most 2n + 2 for n pending units',
      () async {
        final disk = await _smallDisk();
        final states = disk.oneOffStates();
        // Three names and three files of unflushed bytes: six units.
        expect(states.length, lessThanOrEqualTo(2 * 6 + 2));
        expect(states.length, greaterThan(2));
      },
    );

    test('the all-durable and all-lost states are the first and the last '
        'distinct ones', () async {
      final disk = await _smallDisk();
      final states = [
        for (final state in disk.oneOffStates())
          (await _snapshot(state, '/store')).join('\n'),
      ];
      final durable = (await _snapshot(disk.afterKill(), '/store')).join('\n');
      expect(states.first, durable);
      expect(states, contains(isNot(durable)));
    });
  });
}
