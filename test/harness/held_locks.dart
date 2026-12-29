// vm-only: a program a test compiles and starts as a process of its own.
//
// It takes each kind of lock cellar holds, keeps nothing the kind does not
// itself promise to keep, and collects garbage for a second while another
// isolate asks for the lock again and again. Only a compiled program tells:
// the compiler drops a field nobody reads and a variable after its last use,
// and with them the last way to a lock.
import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:cellar/backend.dart' show KeyLockSpace, MaterializedObject;
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:cellar/src/backends/file_system/os/current_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/platform/linux/linux_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/platform/macos/macos_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/platform/windows/windows_file_system_os.dart';
import 'package:cellar/src/foundation/event_loop/event_loop.dart';

import 'host_win32_calls.dart';

/// Completes when a commit renames its body, which then waits for [_mayRename].
final Completer<void> _inRename = Completer<void>();
final Completer<void> _mayRename = Completer<void>();

/// The system's port, whose renames wait: a commit makes them under its lock.
mixin _HoldsRename on FileSystemOs {
  @override
  Future<void> renameOver(String fromPath, String toPath) async {
    if (!_inRename.isCompleted) _inRename.complete();
    await _mayRename.future;
    await super.renameOver(fromPath, toPath);
  }
}

final class _HoldingMacOs extends MacosFileSystemOs with _HoldsRename {}

final class _HoldingLinuxOs extends LinuxFileSystemOs with _HoldsRename {}

final class _HoldingWindowsOs extends WindowsFileSystemOs with _HoldsRename {
  _HoldingWindowsOs() : super(calls: hostWin32Calls());
}

/// Asks for each lock file of a list, for as long as the job says, and answers
/// the paths whose lock was free at any time.
Future<void> _ask(
  ({SendPort answer, List<String> paths, Duration time}) job,
) async {
  final os = currentFileSystemOs();
  final free = <String>{};
  final asked = Stopwatch()..start();
  do {
    for (final path in job.paths) {
      if (await os.isLockFree(path) ?? true) free.add(path);
    }
  } while (asked.elapsed < job.time);
  Isolate.exit(job.answer, free.toList());
}

Future<List<String>> _freeOf(List<String> paths, Duration time) async {
  final answer = ReceivePort();
  await Isolate.spawn(_ask, (
    answer: answer.sendPort,
    paths: paths,
    time: time,
  ));
  return (await answer.first as List<Object?>).cast<String>();
}

/// Which of [paths] were free at any time of a second in which this isolate
/// allocates and lets go, so both parts of the heap are collected many times.
Future<List<String>> _freeWhileCollecting(List<String> paths) async {
  var done = false;
  final free = _freeOf(
    paths,
    const Duration(seconds: 1),
  ).whenComplete(() => done = true);
  var kept = <Object>[];
  while (!done) {
    for (var i = 0; i < 20000; i++) {
      kept.add([i]);
    }
    if (kept.length > 400000) kept = <Object>[];
    await eventLoopTurn();
  }
  return free;
}

List<String> _filesOf(String folder) => [
  for (final entry in Directory(folder).listSync())
    if (entry is File) '$folder/${entry.uri.pathSegments.last}',
];

/// The lock files of [folder] that are held now.
Future<List<String>> _heldIn(String folder) async {
  final paths = _filesOf(folder);
  final free = await _freeOf(paths, Duration.zero);
  return [
    for (final path in paths)
      if (!free.contains(path)) path,
  ];
}

void _say(String kind, List<String> held, List<String> freed) =>
    print('$kind: ${held.length} held, ${freed.isEmpty ? 'kept' : 'let go'}');

/// Takes a lock and forgets it. In a function of its own, so nothing of the
/// caller's frame reaches the lock.
@pragma('vm:never-inline')
Future<void> _takeAndForget(String path) async {
  await currentFileSystemOs().lockFile(path);
}

@pragma('vm:never-inline')
Future<void> _takeKeyAndForget(String root) async {
  final backend = FileSystemBackend(root);
  await backend.capabilities.keyLocks!.take(
    'k',
    KeyLockSpace.change,
    exclusive: true,
    wait: false,
  );
}

/// Makes a handle and forgets its store.
@pragma('vm:never-inline')
Future<MaterializedObject> _handleOf(String root) async {
  final backend = FileSystemBackend(root);
  await backend.write('k', Uint8List(4));
  return backend.capabilities.materializer!.materialize('k');
}

Future<void> main(List<String> args) async {
  final root = args.single;

  // The control: this lock nobody can release, so a collection closes it. If
  // it stays, the program collects nothing and the rest proves nothing.
  await _takeAndForget('$root/forgotten/lock');
  var held = await _heldIn('$root/forgotten');
  _say('a forgotten lock', held, await _freeWhileCollecting(held));

  // A key lock whose hold the application dropped is held for the life of the
  // isolate.
  await _takeKeyAndForget('$root/key');
  held = await _heldIn('$root/key/.cellar/locks');
  _say('a key lock', held, await _freeWhileCollecting(held));

  // The stripe of a commit that waits for its disk.
  final committing = fileSystemBackendWithSeams(
    '$root/commit',
    os: Platform.isWindows
        ? _HoldingWindowsOs()
        : Platform.isMacOS
        ? _HoldingMacOs()
        : _HoldingLinuxOs(),
  );
  final written = committing.write('k', Uint8List(4));
  await _inRename.future;
  held = await _heldIn('$root/commit/.cellar/locks');
  _say('a commit', held, await _freeWhileCollecting(held));
  _mayRename.complete();
  await written;
  print(
    'after the commit: '
    '${(await _heldIn('$root/commit/.cellar/locks')).length} held',
  );
  await committing.dispose();

  // The owner's lock of a store that is open and does nothing.
  final idle = FileSystemBackend('$root/idle');
  await idle.write('k', Uint8List(4));
  held = await _heldIn('$root/idle/.cellar/owners');
  _say('an open store', held, await _freeWhileCollecting(held));
  await idle.dispose();
  print(
    'after the dispose: ${_filesOf('$root/idle/.cellar/owners').length} owners',
  );

  // A handle whose program keeps only its path in mind, and disposes no handle
  // anywhere. Once the owner's lock is free, another instance may sweep the
  // handle's file away.
  final handle = await _handleOf('$root/handle');
  held = await _heldIn('$root/handle/.cellar/owners');
  _say('a live handle', held, await _freeWhileCollecting(held));
  print('its file is there: ${File.fromUri(handle.uri).existsSync()}');
  exit(0);
}
