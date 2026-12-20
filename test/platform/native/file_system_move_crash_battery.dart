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
        // The states of every crash point of the move, by class. Two names
        // for the one body are possible only between two folders. The
        // commit's clock write and the times it sets are more crash points,
        // and the clock's unflushed bytes are more states at each.
        // The one-folder move of an object with metadata onto a free key, by
        // hand (the fake's own rules: a crash point is a mutation; a crash
        // state keeps any subset of a folder's pending entry operations and
        // one of three versions of each inode with pending bytes). The
        // sequence, with each writeFile counted as its two mutations:
        //
        //   n  mutation                         pending after it
        //   1  lockFile (locks exist already)   none
        //   2  createFolder (folder exists)     none
        //   3  overwriteFile clock              clock bytes (x3)
        //   4  writeFile temp, create           F: L1 link temp
        //   5  writeFile temp, bytes            temp bytes (x3)
        //   6  flushFile temp                   F: L1
        //   7  renameOver temp -> sidecar       F: L1, R1 rename
        //   8  flushFolder /store               F: none
        //   9  renameOver src -> dst            F: R2 rename src -> dst
        //  10  flushFolder /store               F: none
        //  11  deleteFile src sidecar           F: U unlink
        //
        // Crash point n is the state after mutations 1..n-1 (the n-th throws),
        // and the completed move is one more point (n = 12). Clock bytes are
        // pending from mutation 3 on, so every state from crash point 4 on has
        // a factor of 3.
        //
        //   crash point  states                                  source  dest
        //   1, 2, 3      nothing pending: 1 each                   3       0
        //   4            clock x3                                  3       0
        //   5            L1 (2) x clock (3)                        6       0
        //   6            L1 (2) x temp (3) x clock (3)            18       0
        //   7            L1 (2) x clock (3)                        6       0
        //   8            L1, R1 (4) x clock (3)                   12       0
        //   9            none x clock (3)                          3       0
        //  10            R2 (2) x clock (3): kept = dest, not = src 3       3
        //  11            none x clock (3): dest                    0       3
        //  12            U (2) x clock (3): dest                   0       6
        //                                                         ---    ---
        //                                                          54      12
        //
        // 54 and 12 agree with the run. The old count of 72 had one more crash
        // point: the time set on the sidecar's temp (a mutation after writeFile
        // with no pending bytes, mutation 6 in that sequence). Its crash point
        // had the L1 (2) x temp (3) x clock (3) = 18 states, and 72 - 18 = 54.
        // The second strict flush of the body's temp is not in this run's
        // count: it is absent at the relaxed level the battery uses.
        // The other seven totals, derived by hand from the mutation log of
        // each scenario (a logging disk counting mutations only, not calls).
        // A crash point n is the state after mutations 1..n-1; the completed
        // move is one more point. A state is the product of each folder's
        // pending entry operations, each subset kept in order, with a rename
        // between two folders as a link in the destination folder and an
        // unlink in the source folder (the unlink kept only with its link),
        // and of three versions of each inode with pending bytes.
        //
        // One folder, the destination exists (other metadata, source without
        // metadata, same size): 10 mutations, the lock files already exist.
        //   createFolder /store (none), overwriteFile clock (clock x3),
        //   writeFile temp (L1), writeFile bytes (temp x3), flushFile temp,
        //   renameOver temp->sidecar (R1), flushFolder /store,
        //   renameOver src->dst (R2), flushFolder /store, deleteFile (U).
        //   state after 0: 1 src | 1: 1 src | 2: 3 src | 3: 6 src (L1 x2 x C3)
        //   | 4: 18 src (L1 x2 x temp3 x C3) | 5: 6 src | 6: 12 src (L1,R1 x4
        //   x C3) | 7: 3 src | 8: R2 kept 3 dst, dropped 3 src | 9: 3 dst
        //   | 10: U x2 x C3 = 6 dst.
        //   source only 1+1+3+6+18+6+12+3+3 = 53; destination only 3+3+6 = 12.
        //
        // Two folders, free key: 14 mutations. lockFile locks/9, createFolder
        // /store/b (a link B in /store), overwriteFile clock, flushFolder
        // /store (B durable), writeFile temp in b (L1, temp x3), flushFile,
        // renameOver temp->sidecar in b (R1), flushFolder /store/b,
        // renameOver a/src->b/dst (L2 in b, U2 in a), flushFolder /store/b
        // (L2 durable, U2 pending), flushFolder /store, flushFolder /store/a
        // (U2 durable), deleteFile a/src.meta.json (U3 in a).
        //   state after 0: 1 src; 1: 1 src; 2: B 2 src; 3: B 2 x C3 = 6 src;
        //   4: C3 = 3 src; 5: L1 2 x C3 = 6 src; 6: L1 2 x temp3 x C3 = 18 src;
        //   7: L1 2 x C3 = 6 src; 8: L1,R1 4 x C3 = 12 src; 9: C3 = 3 src;
        //   10: (L2,U2) in {00,10,11} x C3 = 9: 00 src 3, 10 both 3, 11 dst 3;
        //   11: U2 2 x C3 = 6: dst 3, both 3; 12: U2 2 x C3 = 6: dst 3, both 3;
        //   13: C3 = 3 dst; 14: U3 2 x C3 = 6 dst.
        //   source only 1+1+2+6+3+6+18+6+12+3+3 = 61; both 3+3+3 = 9;
        //   destination only 3+3+3+3+6 = 18.
        //
        // Two folders, the destination exists (other metadata, source without
        // metadata, same size): 11 mutations. createFolder /store/b (exists),
        // overwriteFile clock, writeFile temp in b (L1), writeFile bytes,
        // flushFile, renameOver sidecar (R1), flushFolder /store/b,
        // renameOver a/src->b/dst (L2, U2), flushFolder /store/b, flushFolder
        // /store/a, deleteFile a/src.meta.json (U3).
        //   0: 1 src; 1: 1 src; 2: C3 = 3 src; 3: L1 2 x C3 = 6 src;
        //   4: L1 2 x temp3 x C3 = 18 src; 5: L1 2 x C3 = 6 src;
        //   6: L1,R1 4 x C3 = 12 src; 7: C3 = 3 src;
        //   8: (L2,U2) {00,10,11} x C3 = 9: 00 src 3, 10 both 3, 11 dst 3;
        //   9: U2 2 x C3 = 6: dst 3, both 3; 10: C3 = 3 dst; 11: U3 2 x C3 = 6 dst.
        //   source only 1+1+3+6+18+6+12+3+3 = 53; both 3+3 = 6;
        //   destination only 3+3+3+6 = 15.
        //
        // The totals that changed are these three: one folder with a
        // destination 71 -> 53; two folders free key 79 -> 61; two folders with
        // a destination 71 -> 53 (both 6 and destination only 15 hold).
        // The owner (plan A8, group 2) adds one crash point to each move that
        // is an instance's first temp: its owner file is created and locked
        // at the sidecar's temp, after the clock's overwrite and before the
        // temp's write. Its pending state is the clock's three versions, so
        // every table gains three source-only states and nothing else: the
        // one-folder free key is 54 + 3 = 57, the others 53 + 3 = 56, and the
        // two-folder free key 61 + 3 = 64. The owner file's lock file is
        // created durable, as the commit's lock files are (no pending entry).
        // A move onto an object it ties by size and time moves its body's
        // time one step before the sidecar commit (`_offTieBody`): one more
        // crash point, whose pending state is the clock's three versions. Its
        // tables gain three more source-only states: 56 + 3 = 59 with a
        // destination. Only a same-clock scenario ties, and a free key ties
        // nothing, so the other totals are unchanged.
        expect(classes, switch ((
          placement,
          before == null,
          scenario.sameClock,
        )) {
          ('one folder', true, _) => {
            'source only': 57,
            'destination only': 12,
          },
          ('one folder', false, false) => {
            'source only': 56,
            'destination only': 12,
          },
          ('one folder', false, true) => {
            'source only': 59,
            'destination only': 12,
          },
          (_, true, _) => {
            'source only': 64,
            'both': 9,
            'destination only': 18,
          },
          (_, false, false) => {
            'source only': 56,
            'both': 6,
            'destination only': 15,
          },
          _ => {'source only': 59, 'both': 6, 'destination only': 15},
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
