// vm-only: builds a FileSystemBackend over a VolatileFileSystem, whose port
// file imports dart:io.
import 'dart:async';
import 'dart:io' show FileSystemException;

import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:cellar/src/contract/durability.dart';
import 'package:test/test.dart';

import 'kill_store_check.dart';
import 'volatile_file_system.dart';

/// Runs [act] once per mutation it performs, killing the process at that
/// mutation, and hands [check] a fresh backend over what the kill leaves.
///
/// [arrange] and [act] run on one disk first to count the mutations of
/// [act]; each kill then runs them again on a new disk. [check] also runs
/// once over the disk after [act] completed, with `killedAt` 0.
Future<void> forEveryKillPoint({
  bool checksum = false,
  required Future<void> Function(FileSystemBackend backend) arrange,
  required Future<void> Function(FileSystemBackend backend) act,
  required Future<void> Function(FileSystemBackend fresh, int killedAt) check,
}) async {
  final probe = VolatileFileSystem();
  final probed = fileSystemBackendWithSeams(
    _root,
    os: probe,
    checksum: checksum,
  );
  await arrange(probed);
  final before = probe.mutations;
  await act(probed);
  final points = probe.mutations - before;
  expect(points, greaterThan(0), reason: 'act performed no mutation');
  await _checkAfterKill(
    left: probe.afterKill(),
    checksum: checksum,
    at: 'the completed act',
    check: (fresh) => check(fresh, 0),
  );

  for (var kill = 1; kill <= points; kill++) {
    final disk = VolatileFileSystem();
    final backend = fileSystemBackendWithSeams(
      _root,
      os: disk,
      checksum: checksum,
    );
    await arrange(backend);
    disk.failAt(kill);
    await expectLater(
      act(backend),
      throwsA(isA<SimulatedCrash>()),
      reason: 'act survived a kill at mutation $kill of $points',
    );
    await _checkAfterKill(
      left: disk.afterKill(),
      checksum: checksum,
      at: 'a kill at mutation $kill of $points',
      check: (fresh) => check(fresh, kill),
    );
  }
}

/// Holds the bucket in [left], the disk a crash or a failure at [at] left, to
/// the spec before the store reopens, hands [check] a fresh backend over it,
/// then holds the bucket to the spec after that backend's open sweep.
Future<void> _checkAfterKill({
  required VolatileFileSystem left,
  required bool checksum,
  required String at,
  required Future<void> Function(FileSystemBackend fresh) check,
}) async {
  expect(
    await bucketProblemsBeforeReopen(left, _root),
    isEmpty,
    reason: 'after $at the bucket holds a name the spec does not allow',
  );
  final fresh = fileSystemBackendWithSeams(_root, os: left, checksum: checksum);
  await check(fresh);
  expect(
    await bucketProblemsAfterSweep(left, _root, fresh),
    isEmpty,
    reason: 'the open sweep after $at left a name whose owner is gone',
  );
  // The bound: a sweep given a time 25 hours after the last change on the disk
  // leaves no owner-named leftover, so a store never keeps one for ever.
  final latest = await latestModified(left, _root);
  if (latest != null) {
    await fresh.capabilities.leftovers!.sweep(
      deletionNow: latest.add(const Duration(hours: 25)),
    );
  }
  expect(
    await ownerNamedLeftovers(left, _root),
    isEmpty,
    reason: 'a sweep 25 hours on left a leftover of $at for ever',
  );
}

/// Runs [act] once per mutation it performs, making that mutation throw
/// [error] while the process lives on, and hands [check] the disk the failure
/// leaves and a fresh backend over it.
///
/// [act] must fail with something [thrown] matches at every point. With
/// [mayComplete], a point where [act] swallows the failure and finishes is
/// accepted, as the fallbacks of a recursive delete do.
Future<void> forEveryThrowPoint({
  bool checksum = false,
  required FileSystemException error,
  required Future<void> Function(FileSystemBackend backend) arrange,
  required Future<void> Function(FileSystemBackend backend) act,
  required Matcher thrown,
  bool mayComplete = false,
  required Future<void> Function(
    FileSystemBackend fresh,
    VolatileFileSystem left,
    int thrownAt,
  )
  check,
}) async {
  final probe = VolatileFileSystem();
  final probed = fileSystemBackendWithSeams(
    _root,
    os: probe,
    checksum: checksum,
  );
  await arrange(probed);
  final before = probe.mutations;
  await act(probed);
  final points = probe.mutations - before;
  expect(points, greaterThan(0), reason: 'act performed no mutation');

  for (var point = 1; point <= points; point++) {
    final disk = VolatileFileSystem();
    final backend = fileSystemBackendWithSeams(
      _root,
      os: disk,
      checksum: checksum,
    );
    await arrange(backend);
    disk.throwAt(point, error);
    Object? failure;
    try {
      await act(backend);
    } catch (caught) {
      failure = caught;
    }
    if (failure == null) {
      expect(
        mayComplete,
        isTrue,
        reason: 'act survived a failure at mutation $point of $points',
      );
    } else {
      expect(failure, thrown, reason: 'failure at mutation $point of $points');
    }
    final left = disk.afterKill();
    await _checkAfterKill(
      left: left,
      checksum: checksum,
      at: 'a failure at mutation $point of $points',
      check: (fresh) => check(fresh, left, point),
    );
  }
}

/// [states] with each disk once: two are one here only when no call can tell them
/// apart ([VolatileFileSystem.image]).
Iterable<VolatileFileSystem> differentDisks(
  Iterable<VolatileFileSystem> states,
) {
  final seen = <String>{};
  return states.where((state) => seen.add(state.image));
}

/// Like [forEveryKillPoint], and at each point also hands [check] a fresh
/// backend over every disk state a power cut there could leave
/// (`VolatileFileSystem.crashStates`), each different disk once. Its `returned` argument is true only for the
/// states after [act] completed.
///
/// What [arrange] wrote is made durable before [act] runs, so a state
/// differs from the arranged disk only by what [act] did.
///
/// A [slice] `(part, parts)` checks every state whose number leaves the rest
/// `part`, so a run with many states can be several tests that together check
/// each state once.
///
/// [arrangeOnDisk] runs right after [arrange] on the same disk, for a
/// fixture that must reach the disk without going through the backend, such
/// as a file in a format the backend no longer writes. [now] is the disk's
/// clock, for a test that needs two files to carry the same modification
/// time.
///
/// [level] is the durability the backend runs at. Under `relaxed` the disk runs
/// its barrier model ([FlushModel.barrier]), and under `strict` its durable one.
///
/// A null [level] is `relaxed` as Linux and Android run it: the backend runs at
/// `relaxed`, and the disk's flush is durable, since the port calls a real
/// `fsync` there at both levels. `relaxed` on Apple systems is the barrier.
Future<void> forEveryCrashState({
  bool checksum = false,
  Durability? level,
  required Future<void> Function(FileSystemBackend backend) arrange,
  Future<void> Function(VolatileFileSystem disk)? arrangeOnDisk,
  DateTime Function()? now,
  required Future<void> Function(FileSystemBackend backend) act,
  required Future<void> Function(FileSystemBackend fresh, bool returned) check,
  Future<void> Function(VolatileFileSystem state, bool returned)? checkDisk,
  bool oneOff = false,
  (int part, int parts) slice = (0, 1),
}) async {
  final (part, parts) = slice;
  var met = 0;
  bool mine() => met++ % parts == part;
  VolatileFileSystem newDisk() => VolatileFileSystem(
    now: now,
    flushModel: level == Durability.relaxed
        ? FlushModel.barrier
        : FlushModel.durable,
  );
  final probe = newDisk();
  final probed = fileSystemBackendWithSeams(
    _root,
    os: probe,
    checksum: checksum,
    durability: level ?? Durability.relaxed,
  );
  await arrange(probed);
  await arrangeOnDisk?.call(probe);
  probe.settle();
  final before = probe.mutations;
  await act(probed);
  final points = probe.mutations - before;
  expect(points, greaterThan(0), reason: 'act performed no mutation');
  for (final state
      in oneOff
          ? differentDisks(probe.oneOffStates())
          : probe.differentCrashStates()) {
    if (!mine()) continue;
    await checkDisk?.call(state, true);
    await _checkAfterKill(
      left: state,
      checksum: checksum,
      at: 'a power cut after the completed act',
      check: (fresh) => check(fresh, true),
    );
  }

  for (var kill = 1; kill <= points; kill++) {
    final disk = newDisk();
    final backend = fileSystemBackendWithSeams(
      _root,
      os: disk,
      checksum: checksum,
      durability: level ?? Durability.relaxed,
    );
    await arrange(backend);
    await arrangeOnDisk?.call(disk);
    disk.settle();
    disk.failAt(kill);
    await expectLater(
      act(backend),
      throwsA(isA<SimulatedCrash>()),
      reason: 'act survived a kill at mutation $kill of $points',
    );
    for (final state
        in oneOff
            ? differentDisks(disk.oneOffStates())
            : disk.differentCrashStates()) {
      if (!mine()) continue;
      await checkDisk?.call(state, false);
      await _checkAfterKill(
        left: state,
        checksum: checksum,
        at: 'a power cut at mutation $kill of $points',
        check: (fresh) => check(fresh, false),
      );
    }
  }
}

const String _root = '/store';
