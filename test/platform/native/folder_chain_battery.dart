/// A folder that a failed call created may have its name still pending when
/// the call fails. A later call that returns must make that name durable, so
/// every key it acknowledged survives every power cut: strict in every case,
/// and each test says when it is relaxed.
library;

import 'dart:io' show FileSystemException;
import 'dart:typed_data';

import 'package:cellar/backend.dart' show VolumeDirectory, WriteOptions;
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart'
    show FileSystemBackend, fileSystemBackendWithSeams;
import 'package:cellar/src/contract/durability.dart' show Durability;
import 'package:test/test.dart';

import '../../harness/volatile_file_system.dart';

final Uint8List body = Uint8List.fromList('body'.codeUnits);

var _instances = 0;
var _temps = 0;

/// A new instance over [disk] with names no other instance of the test uses.
FileSystemBackend open(
  VolatileFileSystem disk, {
  String base = '/store',
  Durability level = Durability.strict,
  bool exclude = false,
}) {
  _instances++;
  return fileSystemBackendWithSeams(
    base,
    os: disk,
    durability: level,
    excludeFromBackup: exclude,
    ownerId: _instances.toRadixString(16).padLeft(16, '0'),
    tempName: () => (++_temps).toRadixString(16).padLeft(16, '0'),
  );
}

bool sameBytes(Uint8List? a, Uint8List b) {
  if (a == null || a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// What [key] holds in [fresh] through the store's own calls, or null.
Future<Uint8List?> held(FileSystemBackend fresh, String key) async {
  if (await fresh.head(key) == null) return null;
  return fresh.read(key);
}

/// Mutations of [act] on a store that [arrange] made and settled.
Future<int> pointsOf(
  Future<void> Function(FileSystemBackend b) act, {
  Future<void> Function(FileSystemBackend b)? arrange,
  String base = '/store',
  bool exclude = false,
  Durability level = Durability.strict,
}) async {
  final disk = VolatileFileSystem();
  final b = open(disk, base: base, exclude: exclude, level: level);
  await arrange?.call(b);
  disk.settle();
  final before = disk.mutations;
  await act(b);
  return disk.mutations - before;
}

/// The crash states of [disk] and how many of them do not hold [want] at
/// [key] when a new instance reads it.
Future<(int states, int lost)> keptIn(
  VolatileFileSystem disk,
  String key,
  Uint8List want, {
  String base = '/store',
}) async {
  var states = 0;
  var lost = 0;
  for (final state in disk.crashStates()) {
    states++;
    final got = await held(open(state, base: base), key);
    if (!sameBytes(got, want)) lost++;
  }
  return (states, lost);
}

/// A key that a new instance reads with the [metadata] given, in every state.
Future<(int states, int lost)> metadataKept(
  VolatileFileSystem disk,
  String key,
  Map<String, String> metadata,
) async {
  var states = 0;
  var lost = 0;
  for (final state in disk.crashStates()) {
    states++;
    final info = await open(state).head(key);
    final ok =
        info != null &&
        info.metadata.length == metadata.length &&
        metadata.entries.every((e) => info.metadata[e.key] == e.value);
    if (!ok) lost++;
  }
  return (states, lost);
}

Stream<List<int>> chunks() async* {
  yield body.sublist(0, 2);
  yield body.sublist(2);
}

FileSystemException injected() => FileSystemException('injected', '/store');

/// A disk made by [setup] and settled, whose folder `b` was created by a
/// write of `b/pad` that failed at its [n]-th mutation: the folder exists and
/// its name may still be pending.
Future<VolatileFileSystem> unflushedB(
  int n,
  Durability level, {
  Future<void> Function(FileSystemBackend b)? setup,
  String key = 'b/pad',
}) async {
  final disk = VolatileFileSystem();
  final b = open(disk, level: level);
  await setup?.call(b);
  disk.settle();
  disk.throwAt(n, injected());
  try {
    await open(disk, level: level).write(key, body);
  } catch (_) {}
  disk.settleExcept('/store/b');
  return disk;
}

/// The first mutation of a failed `b/pad` write on a store with `a/s` that
/// leaves folder `b` on the disk.
Future<int> firstPadPointMakingB(Durability level) async {
  final total = await pointsOf(
    (b) => b.write('b/pad', body),
    arrange: (b) => b.write('a/s', body),
    level: level,
  );
  for (var n = 1; n <= total; n++) {
    final disk = VolatileFileSystem();
    await open(disk, level: level).write('a/s', body);
    disk.settle();
    disk.throwAt(n, injected());
    try {
      await open(disk, level: level).write('b/pad', body);
    } catch (_) {}
    if (await disk.folderExists('/store/b')) return n;
  }
  throw StateError('no failing point of b/pad leaves folder b');
}

/// The first mutation of a failed volume create of `b/pad` that leaves the
/// folder `volumes/b` on the disk.
Future<int> firstVolumePointMakingB(Durability level) async {
  final disk = VolatileFileSystem();
  await volumeSetup(disk, open(disk, level: level));
  disk.settle();
  final before = disk.mutations;
  await open(disk, level: level).capabilities.volumes!.create('b/pad');
  final total = disk.mutations - before;
  for (var n = 1; n <= total; n++) {
    final again = VolatileFileSystem();
    await volumeSetup(again, open(again, level: level));
    again.settle();
    again.throwAt(n, injected());
    try {
      await open(again, level: level).capabilities.volumes!.create('b/pad');
    } catch (_) {}
    if (await again.folderExists(volumesB)) return n;
  }
  throw StateError('no failing point of a volume create leaves volumes/b');
}

const String volumesB = '/store/.cellar/volumes/b';

/// Settles a volume `v` and a volume create of `b/pad` failed at [n], which
/// leaves `volumes/b` with its name pending: the parent of `b/w`'s folder.
Future<VolatileFileSystem> unflushedVolumeB(int n, Durability level) async {
  final disk = VolatileFileSystem();
  await volumeSetup(disk, open(disk, level: level));
  disk.settle();
  disk.throwAt(n, injected());
  try {
    await open(disk, level: level).capabilities.volumes!.create('b/pad');
  } catch (_) {}
  disk.settleExcept(volumesB);
  return disk;
}

/// Crash states of a move from `a/s` to `b/x` made on [disk], by a failure at
/// each of its mutations (a kill), then after its return. Every state holds
/// the body under one of the two names; after the return, at strict, under
/// `b/x`. Returns the points and the states that break a rule.
Future<(int points, int states, List<String> broken)> moveOn(
  VolatileFileSystem disk,
  Durability level,
) async {
  final counted = disk.killed();
  final before = counted.mutations;
  await open(counted, level: level).capabilities.mover!.move('a/s', 'b/x');
  final points = counted.mutations - before;

  var states = 0;
  final broken = <String>[];
  for (var k = 1; k <= points; k++) {
    final killed = disk.killed();
    killed.failAt(k);
    try {
      await open(killed, level: level).capabilities.mover!.move('a/s', 'b/x');
    } catch (_) {}
    for (final state in killed.crashStates()) {
      states++;
      final fresh = open(state, level: level);
      final src = await held(fresh, 'a/s');
      final dst = await held(fresh, 'b/x');
      final ok =
          (src != null || dst != null) &&
          (src == null || sameBytes(src, body)) &&
          (dst == null || sameBytes(dst, body));
      if (!ok) broken.add('kill at $k: a state holds neither name whole');
    }
  }

  final done = disk.killed();
  await open(done, level: level).capabilities.mover!.move('a/s', 'b/x');
  if (level == Durability.strict) {
    final (returnedStates, lost) = await keptIn(done, 'b/x', body);
    states += returnedStates;
    if (lost > 0) {
      broken.add('after the return: $lost of $returnedStates states lose b/x');
    }
  } else {
    for (final state in done.crashStates()) {
      states++;
      final fresh = open(state, level: level);
      final src = await held(fresh, 'a/s');
      final dst = await held(fresh, 'b/x');
      if ((src == null || sameBytes(src, body)) &&
          (dst == null || sameBytes(dst, body)) &&
          (src != null || dst != null)) {
        continue;
      }
      broken.add('after the return: a state holds neither name whole');
    }
  }
  return (points, states, broken);
}

/// A volume `v` with one file of the body, made on [disk] through [b].
Future<void> volumeSetup(VolatileFileSystem disk, FileSystemBackend b) async {
  final vol = await b.capabilities.volumes!.create('v') as VolumeDirectory;
  await disk.writeFile('${vol.path}/f', body);
}

/// The size of the volume at [key] in [b], or null when there is none.
Future<int?> volumeSize(FileSystemBackend b, String key) async {
  final volumes = b.capabilities.volumes!;
  if (!(await volumes.keys('')).contains(key)) return null;
  return volumes.size(key);
}

/// Crash states of a move (or copy) of volume `v` into `b/w`, as [moveOn]
/// does for a key. Each state holds the whole volume under one name.
Future<(int points, int states, List<String> broken)> volumeOn(
  VolatileFileSystem disk,
  Durability level, {
  required bool copy,
}) async {
  Future<void> run(FileSystemBackend b) async {
    final volumes = b.capabilities.volumes!;
    if (copy) {
      await volumes.copyTo('v', volumes, 'b/w');
    } else {
      await volumes.moveTo('v', volumes, 'b/w');
    }
  }

  bool whole(int? size) => size == null || size == body.length;

  final counted = disk.killed();
  final before = counted.mutations;
  await run(open(counted, level: level));
  final points = counted.mutations - before;

  var states = 0;
  final broken = <String>[];
  for (var k = 1; k <= points; k++) {
    final killed = disk.killed();
    killed.failAt(k);
    try {
      await run(open(killed, level: level));
    } catch (_) {}
    for (final state in killed.crashStates()) {
      states++;
      final fresh = open(state, level: level);
      final src = await volumeSize(fresh, 'v');
      final dst = await volumeSize(fresh, 'b/w');
      if (!(src != null || dst != null) || !whole(src) || !whole(dst)) {
        broken.add('kill at $k: a state holds neither volume whole');
      }
    }
  }

  final done = disk.killed();
  await run(open(done, level: level));
  for (final state in done.crashStates()) {
    states++;
    final fresh = open(state, level: level);
    final src = await volumeSize(fresh, 'v');
    final dst = await volumeSize(fresh, 'b/w');
    if (level == Durability.strict) {
      if (dst != body.length) {
        broken.add('after the return: a state lacks b/w whole');
      }
    } else {
      // Relaxed promises one whole volume: the copy's source for a copy, and
      // either name for a move.
      final whole = copy
          ? src == body.length
          : src == body.length || dst == body.length;
      if (!whole) broken.add('after the return: no volume is whole (relaxed)');
    }
  }
  return (points, states, broken);
}

void registerFolderChainTests() {
  group('folder chain', () {
    test(
      'killed() keeps every name and byte pending and holds no lock',
      () async {
        final disk = VolatileFileSystem();
        await disk.createFolder('/k');
        await disk.writeFile('/k/f', body);
        final killed = disk.killed();
        expect(
          await killed.fileExists('/k/f'),
          isTrue,
          reason: 'the pending name is visible to a call',
        );
        var withName = 0;
        var withoutName = 0;
        for (final state in killed.crashStates()) {
          if (await state.fileExists('/k/f')) {
            withName++;
          } else {
            withoutName++;
          }
        }
        expect(
          withoutName,
          greaterThan(0),
          reason: 'a state without the pending name must exist',
        );
        expect(
          withName,
          greaterThan(0),
          reason: 'a state with the pending name must exist',
        );
        expect(killed.lockSupported, disk.lockSupported);
      },
    );

    test('settleExcept leaves only the one name pending', () async {
      final disk = VolatileFileSystem();
      await disk.createFolder('/k');
      await disk.writeFile('/k/f', body);
      disk.settleExcept('/k/f');
      var withName = 0;
      var withoutName = 0;
      for (final state in disk.crashStates()) {
        expect(
          await state.folderExists('/k'),
          isTrue,
          reason: 'the folder name was settled, so every state holds it',
        );
        if (await state.fileExists('/k/f')) {
          withName++;
          expect(
            sameBytes(await state.readFile('/k/f'), body),
            isTrue,
            reason: 'the bytes were settled: a state with the name holds them',
          );
        } else {
          withoutName++;
        }
      }
      expect(withName, greaterThan(0));
      expect(withoutName, greaterThan(0));
    });

    test(
      '1 same instance: a failed write, then a write of the key returns',
      () async {
        final points = await pointsOf((b) => b.write('b/x', body));
        final red = <String>[];
        for (var n = 1; n <= points; n++) {
          final disk = VolatileFileSystem()..settle();
          final a = open(disk);
          disk.throwAt(n, injected());
          try {
            await a.write('b/x', body);
          } catch (_) {}
          await a.write('b/x', body);
          final (states, lost) = await keptIn(disk, 'b/x', body);
          if (lost > 0) red.add('fail at $n: $lost of $states states lose b/x');
        }
        expect(
          red,
          isEmpty,
          reason: '${red.length} of $points points are red:\n${red.join('\n')}',
        );
      },
    );

    test('2 a second live instance does the second write', () async {
      final points = await pointsOf((b) => b.write('b/x', body));
      final red = <String>[];
      for (var n = 1; n <= points; n++) {
        final disk = VolatileFileSystem()..settle();
        disk.throwAt(n, injected());
        try {
          await open(disk).write('b/x', body);
        } catch (_) {}
        await open(disk).write('b/x', body);
        final (states, lost) = await keptIn(disk, 'b/x', body);
        if (lost > 0) red.add('fail at $n: $lost of $states states lose b/x');
      }
      expect(
        red,
        isEmpty,
        reason: '${red.length} of $points points are red:\n${red.join('\n')}',
      );
    });

    test(
      '3 a killed process, then a new instance writes on its disk',
      () async {
        final points = await pointsOf((b) => b.write('b/x', body));
        final red = <String>[];
        for (var n = 1; n <= points; n++) {
          final disk = VolatileFileSystem()..settle();
          final a = open(disk);
          disk.failAt(n);
          try {
            await a.write('b/x', body);
          } catch (_) {}
          final killed = disk.killed();
          await open(killed).write('b/x', body);
          final (states, lost) = await keptIn(killed, 'b/x', body);
          if (lost > 0) red.add('kill at $n: $lost of $states states lose b/x');
        }
        expect(
          red,
          isEmpty,
          reason: '${red.length} of $points points are red:\n${red.join('\n')}',
        );
      },
    );

    test('4a writeStream: same instance, failed then returned', () async {
      final points = await pointsOf((b) => b.writeStream('b/x', chunks()));
      final red = <String>[];
      for (var n = 1; n <= points; n++) {
        final disk = VolatileFileSystem()..settle();
        final a = open(disk);
        disk.throwAt(n, injected());
        try {
          await a.writeStream('b/x', chunks());
        } catch (_) {}
        await a.writeStream('b/x', chunks());
        final (states, lost) = await keptIn(disk, 'b/x', body);
        if (lost > 0) red.add('fail at $n: $lost of $states states lose b/x');
      }
      expect(
        red,
        isEmpty,
        reason: '${red.length} of $points points are red:\n${red.join('\n')}',
      );
    });

    test(
      '4b copy from a settled a/s: same instance, failed then returned',
      () async {
        Future<void> arrange(FileSystemBackend b) => b.write('a/s', body);
        final points = await pointsOf(
          (b) => b.copy('a/s', 'b/x'),
          arrange: arrange,
        );
        final red = <String>[];
        for (var n = 1; n <= points; n++) {
          final disk = VolatileFileSystem();
          final a = open(disk);
          await arrange(a);
          disk.settle();
          disk.throwAt(n, injected());
          try {
            await a.copy('a/s', 'b/x');
          } catch (_) {}
          await a.copy('a/s', 'b/x');
          final (states, lost) = await keptIn(disk, 'b/x', body);
          if (lost > 0) red.add('fail at $n: $lost of $states states lose b/x');
        }
        expect(
          red,
          isEmpty,
          reason: '${red.length} of $points points are red:\n${red.join('\n')}',
        );
      },
    );

    test(
      '4c replaceMetadata of an object whose write failed at its last flush',
      () async {
        final meta = {'k': 'v'};
        final points = await pointsOf(
          (b) => b.write('b/x', body, WriteOptions(metadata: meta)),
        );
        final disk = VolatileFileSystem()..settle();
        final a = open(disk);
        disk.throwAt(points, injected());
        try {
          await a.write('b/x', body, WriteOptions(metadata: meta));
        } catch (_) {}
        await a.replaceMetadata('b/x', metadata: {'m': '1'});
        final (states, lost) = await metadataKept(disk, 'b/x', {'m': '1'});
        expect(
          lost,
          0,
          reason: '$lost of $states states lose the metadata after the return',
        );
      },
    );

    test(
      '5 move at relaxed and strict: the old object survives every cut',
      () async {
        final red = <String>[];
        for (final level in [Durability.relaxed, Durability.strict]) {
          final n = await firstPadPointMakingB(level);
          final disk = await unflushedB(
            n,
            level,
            setup: (b) => b.write('a/s', body),
          );
          final (points, states, broken) = await moveOn(disk, level);
          final where =
              '${level.name}: pad fails at $n, $states states over $points '
              'move points';
          red.addAll([for (final message in broken) '$where: $message']);
        }
        expect(red, isEmpty, reason: red.join('\n'));
      },
    );

    test('6 a volume moved or copied into a folder left unflushed keeps the volume', () async {
      final red = <String>[];
      for (final level in [Durability.relaxed, Durability.strict]) {
        final n = await firstVolumePointMakingB(level);
        for (final copy in [false, true]) {
          final disk = await unflushedVolumeB(n, level);
          final (points, states, broken) = await volumeOn(
            disk,
            level,
            copy: copy,
          );
          final where =
              '${level.name} ${copy ? 'copy' : 'move'}: volume create fails at '
              '$n, $states states over $points points';
          red.addAll([for (final message in broken) '$where: $message']);
        }
      }
      expect(red, isEmpty, reason: red.join('\n'));
    });

    test('7 a folder removed by a write of its name, then a write inside it fails, then the first instance writes', () async {
      // The first instance wrote in folder b and keeps the store open. Another
      // instance writes the key `b`: the empty folder b is removed on the
      // conflict path, and the key takes its name. The key is then deleted.
      Future<(VolatileFileSystem, FileSystemBackend)> arranged() async {
        final disk = VolatileFileSystem();
        final first = open(disk);
        await first.write('b/x', body);
        await first.delete('b/x');
        await open(disk).write('b', body);
        expect(
          await disk.fileExists('/store/b'),
          isTrue,
          reason: 'the write of the key b must have removed folder b',
        );
        await open(disk).delete('b');
        disk.settle();
        return (disk, first);
      }

      final (counting, _) = await arranged();
      final before = counting.mutations;
      await open(counting).write('b/y', body);
      final points = counting.mutations - before;
      final red = <String>[];
      for (var k = 1; k <= points; k++) {
        final (disk, first) = await arranged();
        disk.throwAt(k, injected());
        try {
          await open(disk).write('b/y', body);
        } catch (_) {}
        await first.write('b/z', body);
        final (states, lost) = await keptIn(disk, 'b/z', body);
        if (lost > 0) red.add('fail at $k: $lost of $states states lose b/z');
      }
      expect(
        red,
        isEmpty,
        reason: '${red.length} of $points points are red:\n${red.join('\n')}',
      );
    });

    test('8a the base folder never flushed: a write fails at each point, then a write returns', () async {
      const base = '/root/store';
      final points = await pointsOf((b) => b.write('b/x', body), base: base);
      final red = <String>[];
      for (var n = 1; n <= points; n++) {
        final disk = VolatileFileSystem()..settle();
        final a = open(disk, base: base);
        disk.throwAt(n, injected());
        try {
          await a.write('b/x', body);
        } catch (_) {}
        await a.write('b/x', body);
        final (states, lost) = await keptIn(disk, 'b/x', body, base: base);
        if (lost > 0) red.add('fail at $n: $lost of $states states lose b/x');
      }
      expect(
        red,
        isEmpty,
        reason: '${red.length} of $points points are red:\n${red.join('\n')}',
      );
    });

    test('8b the same where the backup setting made the base', () async {
      const base = '/root/store';
      final points = await pointsOf(
        (b) => b.write('b/x', body),
        base: base,
        exclude: true,
      );
      final red = <String>[];
      for (var n = 1; n <= points; n++) {
        final disk = VolatileFileSystem()..settle();
        final a = open(disk, base: base, exclude: true);
        disk.throwAt(n, injected());
        try {
          await a.write('b/x', body);
        } catch (_) {}
        await a.write('b/x', body);
        final (states, lost) = await keptIn(disk, 'b/x', body, base: base);
        if (lost > 0) red.add('fail at $n: $lost of $states states lose b/x');
      }
      expect(
        red,
        isEmpty,
        reason: '${red.length} of $points points are red:\n${red.join('\n')}',
      );
    });
  });
}
