// vm-only: builds a FileSystemBackend over a VolatileFileSystem, whose port
// file imports dart:io.
import 'dart:async';

import 'package:cellar/src/backends/file_system/file_system_backend_native.dart';
import 'package:test/test.dart';

import 'volatile_file_system.dart';

/// Runs [act] once per mutation it performs, killing the process at that
/// mutation, and hands [check] a fresh backend over what the kill leaves.
///
/// [arrange] and [act] run on one disk first to count the mutations of
/// [act]; each kill then runs them again on a new disk. [check] also runs
/// once over the disk after [act] completed, with `killedAt` 0.
Future<void> forEveryKillPoint({
  required Future<void> Function(FileSystemBackend backend) arrange,
  required Future<void> Function(FileSystemBackend backend) act,
  required Future<void> Function(FileSystemBackend fresh, int killedAt) check,
}) async {
  final probe = VolatileFileSystem();
  final probed = FileSystemBackend(_root, os: probe);
  await arrange(probed);
  final before = probe.mutations;
  await act(probed);
  final points = probe.mutations - before;
  expect(points, greaterThan(0), reason: 'act performed no mutation');
  await check(FileSystemBackend(_root, os: probe.afterKill()), 0);

  for (var kill = 1; kill <= points; kill++) {
    final disk = VolatileFileSystem();
    final backend = FileSystemBackend(_root, os: disk);
    await arrange(backend);
    disk.failAt(kill);
    await expectLater(
      act(backend),
      throwsA(isA<SimulatedCrash>()),
      reason: 'act survived a kill at mutation $kill of $points',
    );
    await check(FileSystemBackend(_root, os: disk.afterKill()), kill);
  }
}

/// Like [forEveryKillPoint], and at each point also hands [check] a fresh
/// backend over every disk state a power cut there could leave
/// (`VolatileFileSystem.crashStates`). Its `returned` argument is true only for the
/// states after [act] completed.
///
/// What [arrange] wrote is made durable before [act] runs, so a state
/// differs from the arranged disk only by what [act] did.
///
/// [arrangeOnDisk] runs right after [arrange] on the same disk, for a
/// fixture that must reach the disk without going through the backend, such
/// as a file in a format the backend no longer writes. [now] is the disk's
/// clock, for a test that needs two files to carry the same modification
/// time.
Future<void> forEveryCrashState({
  required Future<void> Function(FileSystemBackend backend) arrange,
  Future<void> Function(VolatileFileSystem disk)? arrangeOnDisk,
  DateTime Function()? now,
  required Future<void> Function(FileSystemBackend backend) act,
  required Future<void> Function(FileSystemBackend fresh, bool returned) check,
}) async {
  final probe = VolatileFileSystem(now: now);
  final probed = FileSystemBackend(_root, os: probe);
  await arrange(probed);
  await arrangeOnDisk?.call(probe);
  probe.settle();
  final before = probe.mutations;
  await act(probed);
  final points = probe.mutations - before;
  expect(points, greaterThan(0), reason: 'act performed no mutation');
  for (final state in probe.crashStates()) {
    await check(FileSystemBackend(_root, os: state), true);
  }

  for (var kill = 1; kill <= points; kill++) {
    final disk = VolatileFileSystem(now: now);
    final backend = FileSystemBackend(_root, os: disk);
    await arrange(backend);
    await arrangeOnDisk?.call(disk);
    disk.settle();
    disk.failAt(kill);
    await expectLater(
      act(backend),
      throwsA(isA<SimulatedCrash>()),
      reason: 'act survived a kill at mutation $kill of $points',
    );
    for (final state in disk.crashStates()) {
      await check(FileSystemBackend(_root, os: state), false);
    }
  }
}

const String _root = '/store';
