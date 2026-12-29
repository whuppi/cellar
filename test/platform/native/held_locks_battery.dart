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

void registerHeldLocksTests() {
  test('in a compiled program that collects garbage, a commit, an open store, '
      'a live handle and a dropped key hold keep their locks', () async {
    final root = await makeTempDir('held_locks_');
    addTearDown(() => deleteTempDir(root));
    final config = await Isolate.packageConfig;
    final program = '${root.path}${Platform.pathSeparator}held_locks.exe';
    final compiled = await Process.run(Platform.resolvedExecutable, [
      'compile',
      'exe',
      '--packages=${config!.toFilePath()}',
      '--output=$program',
      '${Directory.current.path}/test/harness/held_locks.dart',
    ]);
    expect(
      compiled.exitCode,
      0,
      reason: '${compiled.stdout}\n${compiled.stderr}',
    );
    final process = await Process.start(program, ['${root.path}/stores']);
    addTearDown(() => process.kill(ProcessSignal.sigkill));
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
