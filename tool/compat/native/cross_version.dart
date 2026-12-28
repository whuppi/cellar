// vm-only: runs a release tag's code through run_tag.sh, under a timeout, and
// parses the JSON line it prints.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// One op's answer from a tag's build: its text, and the bytes of a read.
final class TagAnswer {
  const TagAnswer(this.text, this.bytes, this.defect);

  final String text;
  final Uint8List? bytes;

  /// The id of the known defect the op met, or null.
  final String? defect;
}

/// What a tag's build answered over a slice of a seed's ops, and the final dump.
final class TagRun {
  const TagRun({
    required this.seed,
    required this.first,
    required this.answers,
    required this.dump,
  });

  final int seed;
  final int first;
  final List<TagAnswer> answers;
  final String dump;
}

/// Runs `tool/compat/run_tag.sh` with `args` under `timeout` and returns the last
/// JSON line of its stdout. Throws [StateError] with the script's stderr when it
/// fails.
/// The release runs started and not yet ended, with their arguments (the folder
/// is one of them). A test registers `killRunningTagProcesses(under:)` with its own
/// folder as its teardown, so none outlives the test and no other test's run dies.
final Map<Process, List<String>> runningTagProcesses = {};

/// The pids of [root] and all its descendants, [root] first.
Future<List<int>> _processTree(int root) async {
  final ps = await Process.run('ps', ['-axo', 'pid=,ppid=']);
  final children = <int, List<int>>{};
  for (final line in (ps.stdout as String).split('\n')) {
    final parts = line.trim().split(RegExp(r'\s+'));
    if (parts.length != 2) continue;
    final pid = int.tryParse(parts[0]);
    final ppid = int.tryParse(parts[1]);
    if (pid == null || ppid == null) continue;
    children.putIfAbsent(ppid, () => []).add(pid);
  }
  final tree = [root];
  for (var i = 0; i < tree.length; i++) {
    tree.addAll(children[tree[i]] ?? const []);
  }
  return tree;
}

Future<bool> _alive(int pid) async =>
    (await Process.run('kill', ['-0', '$pid'])).exitCode == 0;

/// Ends the process [pid] and every process under it, and returns only when none of
/// them is alive. Children go first, with TERM: `run_tag.sh` traps TERM, and its trap
/// removes its worktree. After 15 seconds the survivors get KILL, and this waits at
/// most 5 more seconds for them; a pid still alive then throws, naming it.
///
/// The tree is read again on every pass, and every pid seen is kept: a child that
/// started after an earlier read is still found, and a child whose parent died is
/// still checked.
Future<void> killProcessTree(int pid) async {
  final known = <int>{pid};
  final start = DateTime.now();
  var killing = false;
  while (true) {
    known.addAll(await _processTree(pid));
    final alive = <int>[];
    for (final p in known) {
      if (await _alive(p)) alive.add(p);
    }
    if (alive.isEmpty) return;
    final elapsed = DateTime.now().difference(start);
    if (elapsed > const Duration(seconds: 15)) killing = true;
    if (elapsed > const Duration(seconds: 20)) {
      throw StateError(
        'processes of a release run still alive after KILL: ${alive.join(' ')}',
      );
    }
    for (final p in alive.reversed) {
      Process.killPid(
        p,
        killing ? ProcessSignal.sigkill : ProcessSignal.sigterm,
      );
    }
    await Future<void>.delayed(const Duration(milliseconds: 200));
  }
}

/// Kills the release runs still running whose arguments name [under] (a folder),
/// with their children. Without [under], every run still running is killed.
Future<void> killRunningTagProcesses({String? under}) async {
  for (final entry in runningTagProcesses.entries.toList()) {
    if (under != null && !entry.value.any((a) => a.startsWith(under))) continue;
    await killProcessTree(entry.key.pid);
    runningTagProcesses.remove(entry.key);
  }
}

Future<String> _runTagJsonLine(
  List<String> args,
  Duration timeout, {
  Map<String, String> environment = const {},
}) async {
  final process = await Process.start(
    'bash',
    ['tool/compat/run_tag.sh', ...args],
    environment: {
      ...environment,
      'CELLAR_COMPAT_DART_BIN': File(Platform.resolvedExecutable).parent.path,
    },
  );
  runningTagProcesses[process] = args;
  try {
    final stdoutText = process.stdout.transform(utf8.decoder).join();
    final stderrText = process.stderr.transform(utf8.decoder).join();
    final int code;
    try {
      code = await process.exitCode.timeout(timeout);
    } on TimeoutException {
      await killProcessTree(process.pid);
      throw TimeoutException('run_tag.sh ${args[0]} passed $timeout', timeout);
    }
    final out = await stdoutText;
    final err = await stderrText;
    if (code != 0) {
      throw StateError('run_tag.sh ${args[0]} exited $code: $err');
    }
    return out.split('\n').lastWhere((l) => l.startsWith('{'));
  } finally {
    runningTagProcesses.remove(process);
  }
}

/// Runs ops [first, first + count) of [seed] on the store at [folder], through the
/// API [api] of release [tag], opened under [stack] (`plain`, `chunked` or
/// `encrypted`), and returns its answers and final dump.
Future<TagRun> runTagStore({
  required String tag,
  required int api,
  required String folder,
  required int seed,
  required int count,
  required int first,
  String stack = 'plain',
  Duration timeout = const Duration(minutes: 10),
  Map<String, String> environment = const {},
}) async {
  // run_tag.sh changes into its temp package, so the store path must be absolute.
  final absolute = Directory(folder).absolute.path;
  final line = await _runTagJsonLine(
    [tag, '$api', absolute, '$seed', '$count', '$first', stack],
    timeout,
    environment: environment,
  );
  final json = jsonDecode(line) as Map<String, Object?>;
  final answers = <TagAnswer>[];
  for (final item in json['answers']! as List<Object?>) {
    final answer = item! as Map<String, Object?>;
    final encoded = answer['bytes'];
    answers.add(
      TagAnswer(
        answer['text']! as String,
        encoded is String ? base64.decode(encoded) : null,
        answer['defect'] as String?,
      ),
    );
  }
  // A select run (CELLAR_COMPAT_SELECT) prints no seed, first or dump: the answers
  // alone, in the order given.
  return TagRun(
    seed: seed,
    first: first,
    answers: answers,
    dump: (json['dump'] as String?) ?? '',
  );
}

/// Has the release make the states of `runner/bin/states.dart.in`, each in a
/// folder of its own under [folder], and returns what it answered, by state.
Future<Map<String, Object?>> runTagStates({
  required String tag,
  required String folder,
  Duration timeout = const Duration(minutes: 10),
}) async {
  final line = await _runTagJsonLine([
    tag,
    '1',
    Directory(folder).absolute.path,
    '0',
    '0',
    '0',
    'states',
  ], timeout);
  final json = jsonDecode(line) as Map<String, Object?>;
  return json['states']! as Map<String, Object?>;
}

/// Runs the release's encryptor check (`run_tag.sh <tag> 1 . 1 0 0 encrypt-check`)
/// and returns the decoded JSON it prints: the hex of its bytes for each check
/// plaintext.
Future<Map<String, Object?>> runTagEncryptCheck({
  required String tag,
  Duration timeout = const Duration(minutes: 10),
}) async {
  final line = await _runTagJsonLine([
    tag,
    '1',
    '.',
    '1',
    '0',
    '0',
    'encrypt-check',
  ], timeout);
  return jsonDecode(line) as Map<String, Object?>;
}
