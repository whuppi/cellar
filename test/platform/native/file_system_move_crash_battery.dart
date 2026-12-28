/// A move on the filesystem keeps every crash state legal: the source whole,
/// the destination whole, or both names for the one body, each with the
/// object's own bytes, content type and metadata, and a failed call never
/// damages the source.
library;

import 'dart:io' show FileSystemException;
import 'dart:typed_data';

import 'package:cellar/backend.dart'
    show Durability, ObjectNotFoundError, WriteError, WriteOptions;
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:test/test.dart';

import '../../harness/volatile_file_system.dart';

/// What an object holds, as one comparable line.
typedef Held = ({String bytes, String? type, Map<String, String> metadata});

String show(Held? held) {
  if (held == null) return 'none';
  final metadata = [
    for (final entry in held.metadata.entries) '${entry.key}=${entry.value}',
  ]..sort();
  return '${held.bytes}|${held.type}|${metadata.join(',')}';
}

class Scenario {
  const Scenario(this.name, this.source, this.before, {this.sameClock = false});

  final String name;
  final Held source;

  /// What the destination holds before the move, or null for a free key.
  final Held? before;

  /// Whether the disk stamps every file with one modification time, so the
  /// two bodies cannot be told apart by size and time.
  final bool sameClock;

  VolatileFileSystem disk() => VolatileFileSystem(
    now: sameClock ? () => DateTime.utc(2026, 1, 1) : null,
  );
}

final scenarios = [
  const Scenario('source with metadata onto a free key', (
    bytes: 'moved bytes',
    type: 'moved/type',
    metadata: {'m': '1'},
  ), null),
  const Scenario(
    'source with metadata onto an object with other metadata',
    (bytes: 'moved bytes', type: 'moved/type', metadata: {'m': '1'}),
    (bytes: 'old bytes!!', type: 'old/type', metadata: {'o': '2'}),
  ),
  const Scenario(
    'source without metadata onto an object with metadata',
    (bytes: 'moved bytes', type: null, metadata: {}),
    (bytes: 'old bytes!!', type: 'old/type', metadata: {'o': '2'}),
  ),
  const Scenario(
    'source with metadata onto an object of the same size',
    (bytes: 'same size A', type: 'moved/type', metadata: {'m': '1'}),
    (bytes: 'same size B', type: 'old/type', metadata: {'o': '2'}),
    sameClock: true,
  ),
];

/// Where the two keys live: in one folder, or in two.
const placements = {
  'one folder': ('src', 'dst'),
  'two folders': ('a/src', 'b/dst'),
};

/// A disk that notes which mutating call is the rename of a body.
class NotingDisk extends VolatileFileSystem {
  NotingDisk({super.now});

  int? bodyRenameAt;

  @override
  Future<void> renameOver(String fromPath, String toPath) {
    if (!toPath.endsWith('.meta.json')) bodyRenameAt = mutations + 1;
    return super.renameOver(fromPath, toPath);
  }
}

Uint8List bytes(String text) => Uint8List.fromList(text.codeUnits);

/// A backend over [disk] whose temp names no other backend of this test
/// uses.
FileSystemBackend backendOver(VolatileFileSystem disk, {int from = 0}) {
  var next = from;
  return fileSystemBackendWithSeams(
    '/store',
    os: disk,
    tempName: () => (next++).toRadixString(16).padLeft(16, '0'),
  );
}

Future<void> put(FileSystemBackend backend, String key, Held held) =>
    backend.write(
      key,
      bytes(held.bytes),
      WriteOptions(contentType: held.type, metadata: held.metadata),
    );

/// What [key] holds, read the way a caller reads it. A key that answers
/// `head` null must also answer `exists` false and refuse a read.
Future<Held?> look(FileSystemBackend backend, String key) async {
  final info = await backend.head(key);
  if (info == null) {
    expect(await backend.exists(key), isFalse, reason: 'exists $key');
    await expectLater(
      backend.read(key),
      throwsA(isA<ObjectNotFoundError>()),
      reason: 'read $key',
    );
    return null;
  }
  return (
    bytes: String.fromCharCodes(await backend.read(key)),
    type: info.contentType,
    metadata: info.metadata,
  );
}

/// The crash class of a disk that holds [source] and [dest] after a move of
/// [moved] onto an object that was [before].
String classify(Held? source, Held? dest, Held moved, Held? before) {
  final s = show(source);
  final d = show(dest);
  final m = show(moved);
  if (s == m && d == show(before)) return 'source only';
  if (source == null && d == m) return 'destination only';
  if (s == m && d == m) return 'both';
  return 'ILLEGAL source=$s destination=$d';
}

void registerFileSystemMoveCrashTests() {
  for (final MapEntry(key: placement, value: (srcKey, dstKey))
      in placements.entries) {
    for (final model in FlushModel.values) {
      for (final level in Durability.values) {
        test('a power cut after a move has returned, $placement, a '
            '${model.name} disk, ${level.name}: metadata of the source that '
            'comes back is never answered, and the next open removes '
            'it', () async {
          final held = scenarios.first.source;
          final disk = VolatileFileSystem(flushModel: model);
          FileSystemBackend open(VolatileFileSystem disk) =>
              fileSystemBackendWithSeams('/store', os: disk, durability: level);
          await put(open(disk), srcKey, held);
          disk.settle();
          await open(disk).capabilities.mover!.move(srcKey, dstKey);

          final left = '/store/$srcKey.meta.json';
          var cameBack = 0;
          for (final state in disk.differentCrashStates()) {
            Future<List<String>> listed(FileSystemBackend store) async => [
              for (final entry in (await store.listPage('', limit: 9)).entries)
                entry.key,
            ];
            if (await state.fileExists('/store/$srcKey')) {
              // The move itself is undone, which only this level allows.
              expect(level, Durability.relaxed);
              expect(show(await look(open(state), srcKey)), show(held));
              continue;
            }
            final isLeft = await state.fileExists(left);
            if (isLeft) cameBack++;
            // Another instance holds every key's lock, so the sweep of this
            // open has to leave the file: what is answered beside it.
            final locks = [
              for (var i = 0; i < 16; i++)
                await state.lockFile(
                  '/store/.cellar/locks/${i.toRadixString(16)}',
                ),
            ];
            final beside = open(state);
            expect(await listed(beside), [dstKey]);
            expect(await look(beside, srcKey), isNull);
            expect(await state.fileExists(left), isLeft);
            for (final lock in locks) {
              await lock.release();
            }

            final next = open(state);
            expect(await listed(next), [dstKey]);
            expect(await state.fileExists(left), isFalse);
            expect(await look(next, srcKey), isNull);
            expect(show(await look(next, dstKey)), show(held));
          }
          expect(cameBack, greaterThan(0), reason: 'the case is met');
        });
      }
    }
  }

  for (final MapEntry(key: placement, value: (srcKey, dstKey))
      in placements.entries) {
    for (final scenario in scenarios) {
      test('every crash state of a move, $placement: ${scenario.name}', () async {
        final base = scenario.disk();
        final seeding = backendOver(base, from: 0x1000);
        await put(seeding, srcKey, scenario.source);
        final before = scenario.before;
        if (before != null) await put(seeding, dstKey, before);
        base.settle();

        final classes = <String, int>{};
        var crashPoints = 0;
        // The move has fewer than 60 mutating calls: the loop ends when one
        // run completes before its crash point.
        for (var n = 1; n <= 60; n++) {
          final run = base.crashStates().single;
          run.failAt(n);
          var crashed = false;
          try {
            await backendOver(run).capabilities.mover!.move(srcKey, dstKey);
          } on SimulatedCrash {
            crashed = true;
          }
          if (crashed) crashPoints++;
          for (final state in run.crashStates()) {
            final backend = backendOver(state, from: 0x2000);
            final source = await look(backend, srcKey);
            final dest = await look(backend, dstKey);
            final kind = classify(source, dest, scenario.source, before);
            expect(kind, isNot(startsWith('ILLEGAL')), reason: 'crash at $n');
            classes[kind] = (classes[kind] ?? 0) + 1;

            // A second move of the same pair completes, or finds the source
            // gone because the first one had.
            if (source == null) {
              await expectLater(
                backend.capabilities.mover!.move(srcKey, dstKey),
                throwsA(isA<ObjectNotFoundError>()),
              );
            } else {
              await backend.capabilities.mover!.move(srcKey, dstKey);
            }
            expect(await look(backend, srcKey), isNull);
            expect(show(await look(backend, dstKey)), show(scenario.source));
          }
          if (!crashed) break;
          expect(n, lessThan(60), reason: 'the move never completed');
        }
        expect(crashPoints, greaterThan(5));
        expect(classes.keys, everyElement(isNot(startsWith('ILLEGAL'))));
        expect(classes.containsKey('source only'), isTrue);
        expect(classes.containsKey('destination only'), isTrue);
        // The states of every crash point of the move, by class, derived by
        // hand from the order of the move's mutations.
        //
        // The rules: crash point n is the disk after mutations 1..n-1, and
        // the completed move is one more point. A point has one state per
        // subset of each folder's pending names (a rename between two folders
        // is a link in one and an unlink in the other, the unlink kept only
        // with its link), times four for each file with pending bytes: three
        // choices that a crash can leave (what was there, the first half, the
        // whole) and the zero-filled length, which no flush ordered. A new
        // file's name is pending until its folder is flushed, a lock file's
        // too, and a state without the name counts at each point until then.
        //
        //   C  the clock's bytes: x4 from its write to the end
        //   O  the owner file's name, L  the temp's name,
        //   S  the new stripe lock file's name: x2 each while pending
        //   T  the temp's bytes: x4 while pending
        //
        // A point's count per class is the product of the factors above, with
        // four, not three, for each file with pending bytes: the rows below.
        //
        // One folder, the destination exists: 19 mutations. The instance is new,
        // so its first commit flushes the names of the reserved folder, the
        // bucket and the root, and its owner file with the chain of that.
        //
        //   after mutation               states                source  dest
        //    0  nothing                  1                        1       0
        //  1-3  flush .cellar, bucket, / 1 each                   3       0
        //    4  createFolder (exists)    1                        1       0
        //    5  overwriteFile clock      C                        4       0
        //    6  flush the chain: bucket  C                        4       0
        //    7  lockFile owner, created  O C                      8       0
        //    8  flush owner file         O C                      8       0
        //    9  flush owners             C                        4       0
        //   10  flush .cellar            C                        4       0
        //   11  flush bucket             C                        4       0
        //   12  writeFile temp, created  L C                      8       0
        //   13  writeFile temp, bytes    L T C                   32       0
        //   14  flush temp               L C                      8       0
        //   15  rename temp to sidecar   L, rename (4) C         16       0
        //   16  flush bucket             C                        4       0
        //   17  rename src to dst        rename (2) C             4       4
        //   18  flush the chain: bucket  C                        0       4
        //   19  deleteFile src sidecar   unlink (2) C             0       8
        //                                                       113      16
        //
        // Two folders, the destination exists: 22 mutations. The chain is b and
        // the bucket, so the flush before the rename has one more point with C;
        // the rename spans the folders, and the last flush names b, the bucket
        // and a.
        //
        //   after mutation               states         source  both  dest
        //    0..17  as 0..16 above, and one more C         113     0     0
        //   18  rename a/src to b/dst    3 of 4, C           4     4     4
        //   19  flush b                  unlink (2) C        0     4     4
        //   20  flush bucket             unlink (2) C        0     4     4
        //   21  flush a                  C                   0     0     4
        //   22  deleteFile src sidecar   unlink (2) C        0     0     8
        //                                                  117    12    24
        //
        // A destination of the same size and time (the same clock) is told
        // apart by moving the body's time one step, after the clock's write: one
        // more point with C, so 4 more source-only states.
        //
        // One folder, a free key: 20 mutations. A stripe lock file is created
        // first, and nothing in the move flushes the folder of the lock files,
        // so S doubles every point after it.
        //   source only 1 + 2 x 113 = 227; destination only 2 x 16 = 32.
        //
        // Two folders, a free key: 23 mutations, so 24 points, the last one
        // the completed move. Each row names what is pending at that point and
        // computes its states from the factors: 2 for a pending name (kept or
        // not), 2 for a pending rename or unlink of a name, 3 for the atomic
        // rename between the two folders (none, the link only, or both), 4 for
        // a file's bytes that no flush has ordered (what was there, the first
        // half, the whole, the zero-filled length), and 1 for bytes already
        // durable. Columns: the states that give source only, both, and
        // destination only.
        //
        //   point  what is pending                       states  src  both  dst
        //     1    nothing                                  1      1    0     0
        //     2    lock L pending (2)                       2      2    0     0
        //     3    lock L pending (2)                       2      2    0     0
        //     4    lock L pending (2)                       2      2    0     0
        //     5    lock L pending (2)                       2      2    0     0
        //     6    lock L (2), folder b pending (2)         4      4    0     0
        //     7    L (2), b (2), clock bytes (4)           16     16    0     0
        //     8    L (2), b (2), clock bytes (4)           16     16    0     0
        //     9    b flushed; L (2), clock (4)              8      8    0     0
        //    10    L (2), clock (4), owner name (2)        16     16    0     0
        //    11    L (2), clock (4), owner name (2)        16     16    0     0
        //    12    owner flushed; L (2), clock (4)          8      8    0     0
        //    13    L (2), clock (4)                         8      8    0     0
        //    14    L (2), clock (4)                         8      8    0     0
        //    15    L (2), clock (4), temp name (2)         16     16    0     0
        //    16    L (2), clock (4), temp name (2),
        //          temp bytes unordered (4)                64     64    0     0
        //    17    L (2), clock (4), temp name (2),
        //          temp bytes durable                      16     16    0     0
        //    18    L (2), clock (4), temp name (2),
        //          temp rename to dst.meta.json (2)        32     32    0     0
        //    19    L (2), clock (4)                         8      8    0     0
        //    20    L (2), clock (4), atomic rename of
        //          the body across b and a (3)            24      8    8     8
        //    21    L (2), clock (4), unlink of the
        //          source name (2)                        16      0    8     8
        //    22    as 21                                  16      0    8     8
        //    23    L (2), clock (4)                         8      0    0     8
        //    24    completed: unlink of the source
        //          sidecar (2), L (2), clock (4)          16      0    0    16
        //
        // Column sums: source only 253, both 24, destination only 48.
        // Source-only rows 1 to 20 are 1+2+2+2+2+4+16+16+8+16+16+8+8+8+16+64+16
        // +32+8+8 = 253; the rows with both are 20, 21 and 22: 8+8+8 = 24;
        // destination only is 20 to 24: 8+8+8+8+16 = 48.
        expect(classes, switch ((
          placement,
          before == null,
          scenario.sameClock,
        )) {
          ('one folder', true, _) => {
            'source only': 227,
            'destination only': 32,
          },
          ('one folder', false, false) => {
            'source only': 113,
            'destination only': 16,
          },
          ('one folder', false, true) => {
            'source only': 117,
            'destination only': 16,
          },
          (_, true, _) => {
            'source only': 253,
            'both': 24,
            'destination only': 48,
          },
          (_, false, false) => {
            'source only': 117,
            'both': 12,
            'destination only': 24,
          },
          _ => {'source only': 121, 'both': 12, 'destination only': 24},
        }, reason: '$placement: ${scenario.name}');
      });
    }
  }

  for (final MapEntry(key: placement, value: (srcKey, dstKey))
      in placements.entries) {
    for (final scenario in scenarios) {
      test('a failing call, $placement: ${scenario.name}, leaves the source '
          'whole or the destination whole, and no write temp', () async {
        for (var n = 1; n <= 60; n++) {
          final disk = NotingDisk(
            now: scenario.sameClock ? () => DateTime.utc(2026, 1, 1) : null,
          );
          final backend = backendOver(disk);
          await put(backend, srcKey, scenario.source);
          final before = scenario.before;
          if (before != null) await put(backend, dstKey, before);
          disk.settle();
          disk.throwAt(n, FileSystemException('injected failure', '/store'));
          final firstMutation = disk.mutations;
          disk.bodyRenameAt = null;

          Object? failure;
          try {
            await backend.capabilities.mover!.move(srcKey, dstKey);
          } on Object catch (error) {
            failure = error;
          }
          if (failure == null) {
            expect(n, greaterThan(3), reason: 'the move makes mutating calls');
            break;
          }
          expect(failure, isA<WriteError>(), reason: 'failing call $n');
          final renameAt = disk.bodyRenameAt;
          // The failing call is the rename itself or any call before it: the
          // source is whole and the destination as it was.
          final committed = renameAt != null && n + firstMutation > renameAt;
          final source = await look(backend, srcKey);
          final dest = await look(backend, dstKey);
          final kind = classify(source, dest, scenario.source, before);
          expect(
            kind,
            committed ? 'destination only' : 'source only',
            reason: 'failing call $n, rename at $renameAt',
          );
          final temps = [
            await for (final entry in disk.listFolder('/', recursive: true))
              if (entry.path.contains(FileSystemBackend.writeTempSuffix))
                entry.path,
          ];
          expect(temps, isEmpty, reason: 'failing call $n');
          expect(n, lessThan(60), reason: 'the move never completed');
        }
      });
    }
  }
}
