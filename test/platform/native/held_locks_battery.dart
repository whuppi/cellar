/// No lock is let go while somebody may still release it, or while its holder
/// has no way to: a collection closes only a lock nobody can reach.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:test/test.dart';

import '../../harness/step_log.dart';
import '../../harness/temp_dir.dart';
import '../../harness/timeouts.dart';

/// Compiles the program [name] of test/harness into [folder] and starts it with
/// [arguments].
Future<Process> _compiled(
  String name,
  Directory folder,
  List<String> arguments,
) async {
  final config = await Isolate.packageConfig;
  final program = '${folder.path}${Platform.pathSeparator}$name.exe';
  final compiled = await Process.run(Platform.resolvedExecutable, [
    'compile',
    'exe',
    '--packages=${config!.toFilePath()}',
    '--output=$program',
    '${Directory.current.path}/test/harness/$name.dart',
  ]);
  expect(
    compiled.exitCode,
    0,
    reason: '${compiled.stdout}\n${compiled.stderr}',
  );
  final process = await Process.start(program, arguments);
  addTearDown(() => process.kill(ProcessSignal.sigkill));
  return process;
}

void registerHeldLocksTests() {
  for (final (how, file) in [
    ('each', 'a lock'),
    ('open', 'the lock of a file that stays open'),
  ]) {
    test('in a compiled program that kills isolates at random moments while '
        'they take and release $file, no lock is left', () async {
      // A lock whose finalizer came after it, or went before it, is left in about
      // one kill of ten.
      //
      // A kill in the middle of the open leaves the open file, whose lock nobody
      // has. Windows deletes no such file while its process runs, and this one
      // has ended.
      final root = await makeTempDir('killed_locks_');
      addTearDown(() => deleteTempDir(root));
      final locks = Directory('${root.path}/locks')..createSync();
      final process = await _compiled('killed_locks', root, [
        locks.path,
        '2000',
        how,
      ]);
      final said = process.stdout.transform(utf8.decoder).join();
      final failed = process.stderr.transform(utf8.decoder).join();
      final code = await process.exitCode.boundedStep(
        const Duration(seconds: 40),
        'the program ends by itself',
      );
      expect(code, 0, reason: await failed);
      expect((await said).trim(), '2000 kills, 0 locks left');
    }, timeout: t(60));
  }

  test('in a compiled program that collects garbage, a commit, an open store, '
      'a live handle and a dropped key hold keep their locks', () async {
    final root = await makeTempDir('held_locks_');
    addTearDown(() => deleteTempDir(root));
    final process = await _compiled('held_locks', root, [
      '${root.path}/stores',
    ]);
    final said = process.stdout.transform(utf8.decoder).join();
    final failed = process.stderr.transform(utf8.decoder).join();
    final code = await process.exitCode.boundedStep(
      const Duration(seconds: 30),
      'the program ends by itself',
    );
    expect(code, 0, reason: await failed);
    expect(const LineSplitter().convert(await said), [
      // Nobody can release this one: it shows that the program collects.
      'a forgotten lock: 1 held, let go',
      'a key lock: 1 held, kept',
      'a commit: 1 held, kept',
      'after the commit: 0 held',
      'an open store: 1 held, kept',
      'after the dispose: 0 owners',
      'a live handle: 1 held, kept',
      'its file is there: true',
    ]);
  }, timeout: t(60));
}
