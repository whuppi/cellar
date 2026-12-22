/// A move on the filesystem keeps every crash state legal: the source whole,
/// the destination whole, or both names for the one body, each with the
/// object's own bytes, content type and metadata, and a failed call never
/// damages the source.
library;

import 'dart:io' show FileSystemException;
import 'dart:typed_data';

import 'package:cellar/backend.dart'
    show ObjectNotFoundError, WriteError, WriteOptions;
import 'package:cellar/src/backends/file_system/file_system_backend_native.dart';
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
    if (!fromPath.contains('.meta.json')) bodyRenameAt = mutations + 1;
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
            await backendOver(run).move(srcKey, dstKey);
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
                backend.move(srcKey, dstKey),
                throwsA(isA<ObjectNotFoundError>()),
              );
            } else {
              await backend.move(srcKey, dstKey);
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
        // with its link), times three for each file with pending bytes. A new
        // file's name is pending until its folder is flushed, a lock file's
        // too, and a state without the name counts at each point until then.
        //
        //   C  the clock's bytes: x3 from its write to the end
        //   O  the owner file's name, L  the temp's name,
        //   S  the new stripe lock file's name: x2 each while pending
        //   T  the temp's bytes: x3 while pending
        //
        // One folder, the destination exists: 19 mutations. The instance is new,
        // so its first commit flushes the names of the reserved folder, the
        // bucket and the root, and its owner file with the chain of that.
        //
        //   after mutation               states                source  dest
        //    0  nothing                  1                        1       0
        //  1-3  flush .cellar, bucket, / 1 each                   3       0
        //    4  createFolder (exists)    1                        1       0
        //    5  overwriteFile clock      C                        3       0
        //    6  flush the chain: bucket  C                        3       0
        //    7  lockFile owner, created  O C                      6       0
        //    8  flush owner file         O C                      6       0
        //    9  flush owners             C                        3       0
        //   10  flush .cellar            C                        3       0
        //   11  flush bucket             C                        3       0
        //   12  writeFile temp, created  L C                      6       0
        //   13  writeFile temp, bytes    L T C                   18       0
        //   14  flush temp               L C                      6       0
        //   15  rename temp to sidecar   L, rename (4) C         12       0
        //   16  flush bucket             C                        3       0
        //   17  rename src to dst        rename (2) C             3       3
        //   18  flush the chain: bucket  C                        0       3
        //   19  deleteFile src sidecar   unlink (2) C             0       6
        //                                                        80      12
        //
        // Two folders, the destination exists: 22 mutations. The chain is b and
        // the bucket, so the flush before the rename has one more point with C;
        // the rename spans the folders, and the last flush names b, the bucket
        // and a.
        //
        //   after mutation               states         source  both  dest
        //    0..17  as 0..16 above, and one more C          80     0     0
        //   18  rename a/src to b/dst    3 of 4, C           3     3     3
        //   19  flush b                  unlink (2) C        0     3     3
        //   20  flush bucket             unlink (2) C        0     3     3
        //   21  flush a                  C                   0     0     3
        //   22  deleteFile src sidecar   unlink (2) C        0     0     6
        //                                                   83     9    18
        //
        // A destination of the same size and time (the same clock) is told
        // apart by moving the body's time one step, after the clock's write: one
        // more point with C, so 3 more source-only states.
        //
        // One folder, a free key: 20 mutations. A stripe lock file is created
        // first, and nothing in the move flushes the folder of the lock files,
        // so S doubles every point after it.
        //   source only 1 + 2 x 80 = 161; destination only 2 x 12 = 24.
        //
        // Two folders, a free key: 23 mutations. The stripe lock file, the three
        // flushes of the instance, then folder b is created. Its name B is x2
        // until the chain's flush of the bucket: after b's creation, after the
        // clock and after the flush of b itself.
        //   source only 1 + 2 x (1 + 3 + B 2 + B C 6 + B C 6 + C 3 + owner 21
        //   + temp 42 + flush b 3 + rename 3) = 181; both 2 x 9 = 18;
        //   destination only 2 x 18 = 36.
        expect(classes, switch ((
          placement,
          before == null,
          scenario.sameClock,
        )) {
          ('one folder', true, _) => {
            'source only': 161,
            'destination only': 24,
          },
          ('one folder', false, false) => {
            'source only': 80,
            'destination only': 12,
          },
          ('one folder', false, true) => {
            'source only': 83,
            'destination only': 12,
          },
          (_, true, _) => {
            'source only': 181,
            'both': 18,
            'destination only': 36,
          },
          (_, false, false) => {
            'source only': 83,
            'both': 9,
            'destination only': 18,
          },
          _ => {'source only': 86, 'both': 9, 'destination only': 18},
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
            await backend.move(srcKey, dstKey);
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
