// vm-only: a store written by release v1.0.0's real code, under each of five
// stacks, is continued by today's code, and the combined run agrees with the model
// over all 300 ops. Each run draws its ops from its seed's mix and the seeds the
// plan gives its stack (core/fixture_plan.dart), as the committed fixtures do.
// Tagged `cross-version`: `make test-cross-version` runs it; `make check` does not.
//
// The stacks are the ones a 1.0.0 app opens (`tool/compat/runner/open_api_1`):
// `plain` (Cellar over a file system folder), `chunked` (ChunkedBackend over it),
// `encrypted` (Cellar's encryption layer over it), `chunked64` (a 64-byte chunk)
// and `chunkedEncrypted` (encryption over a chunked backend). Today's side opens the same
// folder the way docs/MIGRATION.md tells a 1.0.0 app to open it after upgrading:
// `plain` by `Cellar.withBackends` over `FileSystemBackend`; `chunked` by
// `ChunkedBackendUpgrade(oldStore:, current:)`, both over that folder; `encrypted`
// by `Cellar.withBackends` with `encryption:` over `FileSystemBackend`.
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';

import '../../../tool/compat/api_1/known_defects.dart';
import '../../../tool/compat/api_2/adapter.dart';
import '../../../tool/compat/core/dump.dart';
import '../../../tool/compat/core/fixture_plan.dart';
import '../../../tool/compat/core/fixture_stacks.dart';
import '../../../tool/compat/core/model.dart';
import '../../../tool/compat/core/ops.dart';
import '../../../tool/compat/core/run.dart';
import '../../../tool/compat/core/text.dart';
import '../../../tool/compat/native/cross_version.dart';
import '../../../tool/compat/native/old_states.dart';
import '../../harness/timeouts.dart';
import 'compat_today_cellar.dart';

/// The release whose code writes the first half.
const String _tag = 'v1.0.0';

/// The ops the release writes: 0 to 149. Today's code continues from 150.
const int _split = 150;
const int _total = 300;

/// The stacks the battery runs, each on every seed.
const List<String> _stacks = [
  'plain',
  'chunked',
  'encrypted',
  'chunked64',
  'chunkedEncrypted',
];

String _replay(int seed, String stack) =>
    'dart test test/runners/native_file_system_runner_test.dart '
    '-n "seed $seed: .*$stack stack"';

/// Fails when the actual answer is not the model's [expected] answer for op
/// [index].
void _expectSame({
  required int seed,
  required String stack,
  required int index,
  required String build,
  required Op op,
  required Answer expected,
  required String actualText,
  required Uint8List? actualBytes,
}) {
  if (expected.matches(Answer(actualText, actualBytes))) return;
  fail(
    'seed $seed, stack $stack, op $index, build $build: ${op.describe()}\n'
    '  expected: ${expected.text}\n'
    '  actual:   $actualText\n'
    'replay: ${_replay(seed, stack)}',
  );
}

Future<void> _runStack(int seed, String stack) async {
  final scratch =
      Platform.environment['CELLAR_COMPAT_SCRATCH'] ??
      (throw StateError(
        'set CELLAR_COMPAT_SCRATCH to a folder for the temp packages',
      ));
  final root = Directory(scratch).absolute
      .createTempSync('cross_${stack}_$seed');
  addTearDown(() => killRunningTagProcesses(under: root.path));
  try {
    final folder = '${root.path}/store';
    // The seed's own mix, the one the committed fixtures and the plan use.
    final ops = generateOps(seed, _total, mix: opMixOf(1, stack, seed));
    final model = ModelStore(defects: api1KnownDefectsFor(stack));

    // (a) the release writes its half; its answers agree with the model.
    final old = await runTagStore(
      tag: _tag,
      api: 1,
      folder: folder,
      seed: seed,
      count: _split,
      first: 0,
      stack: stack,
      environment: {'CELLAR_COMPAT_MIX': mixNameOf(1, stack, seed)},
    );
    for (var i = 0; i < _split; i++) {
      final expected = model.apply(ops[i]);
      if (expected.defectId != null) {
        // The run goes on: the release's own answer is the model's.
        print(
          'known defect: ${expected.defectId} seed $seed stack $stack op $i '
          '(${ops[i].describe()})',
        );
      }
      _expectSame(
        seed: seed,
        stack: stack,
        index: i,
        build: _tag,
        op: ops[i],
        expected: expected,
        actualText: old.answers[i].text,
        actualBytes: old.answers[i].bytes,
      );
    }
    // The release's own dump of its store, read through the same table: a key
    // the release cannot read has the line the table gives it.
    expect(
      old.dump,
      StoreDump.ofModel(model),
      reason:
          'seed $seed, stack $stack: the $_tag dump after op ${_split - 1} '
          'differs from the model\n'
          'replay: ${_replay(seed, stack)}',
    );

    // (b) today's code opens the release's store under the same stack and
    // continues it.
    final (cellar, backends) = todayCellar(stack, folder);
    await cellar.open();
    final today = CellarCompatStore(cellar);
    // Today's code follows the contract from the disk the release left.
    final todayModel = ModelStore.continuing(model);
    for (var i = _split; i < _total; i++) {
      final expected = todayModel.apply(ops[i]);
      final actual = await runOne(today, ops[i]);
      _expectSame(
        seed: seed,
        stack: stack,
        index: i,
        build: 'today',
        op: ops[i],
        expected: expected,
        actualText: actual.text,
        actualBytes: actual.bytes,
      );
    }

    // (c) the final dumps agree over all 300 ops.
    final todayDump = await StoreDump.of(today);
    expect(
      todayDump,
      StoreDump.ofModel(todayModel),
      reason:
          'seed $seed, stack $stack: the final dump differs\n'
          'replay: ${_replay(seed, stack)}',
    );
    await today.dispose();
    for (final backend in backends) {
      await backend.dispose();
    }
  } finally {
    root.deleteSync(recursive: true);
  }
}

/// The processes whose command line names [folder], as `pid command` lines.
Future<List<String>> _processesNaming(String folder) async {
  final result = await Process.run('ps', ['-axo', 'pid=,command=']);
  return [
    for (final line in (result.stdout as String).split('\n'))
      if (line.contains(folder)) line.trim(),
  ];
}

/// The worktrees git lists under [path].
Future<List<String>> _worktreesNaming(String path) async {
  final result = await Process.run('git', ['worktree', 'list', '--porcelain']);
  return [
    for (final line in (result.stdout as String).split('\n'))
      if (line.startsWith('worktree ') && line.contains(path)) line,
  ];
}

/// A release run that its timeout cuts must not outlive its test: no process
/// may still name its folder, and git must not keep its worktree.
void _registerKillTests() {
  group('a timed-out release run leaves no process behind', () {
    test(
      'no process names its folder, and no worktree is left',
      () async {
        final scratch =
            Platform.environment['CELLAR_COMPAT_SCRATCH'] ??
            (throw StateError(
              'set CELLAR_COMPAT_SCRATCH to a folder for the temp packages',
            ));
        final root = Directory(scratch).absolute.createTempSync('kill_check_');
        addTearDown(() => killRunningTagProcesses(under: root.path));
        addTearDown(() => root.deleteSync(recursive: true));
        final folder = '${root.path}/store';
        await expectLater(
          runTagStore(
            tag: _tag,
            api: 1,
            folder: folder,
            seed: 201,
            count: _total,
            first: 0,
            stack: 'chunked64',
            timeout: const Duration(seconds: 3),
            // No mix named: the live mix. Its bodies make this run far longer
            // than the 3 seconds, so the cut always lands inside it.
          ),
          throwsA(isA<TimeoutException>()),
        );
        // runTagStore throws only after killProcessTree returned, which means every
        // process of the run is gone: the assertions read straight after the throw.
        expect(
          await _processesNaming(folder),
          isEmpty,
          reason: 'a process of the cut run outlived its test',
        );
        expect(
          await _worktreesNaming(root.path),
          isEmpty,
          reason: 'a worktree of the cut run was left registered',
        );
      },
      tags: 'cross-version',
      timeout: t(60),
    );

    test(
      'one test\'s teardown leaves another test\'s run alive',
      () async {
        final scratch =
            Platform.environment['CELLAR_COMPAT_SCRATCH'] ??
            (throw StateError(
              'set CELLAR_COMPAT_SCRATCH to a folder for the temp packages',
            ));
        final mine = Directory(scratch).absolute
            .createTempSync('kill_scope_mine_');
        final other = Directory(scratch).absolute
            .createTempSync('kill_scope_other_');
        addTearDown(() => mine.deleteSync(recursive: true));
        addTearDown(() async {
          await killRunningTagProcesses(under: other.path);
          other.deleteSync(recursive: true);
        });
        // Another test's run: it must finish, whatever this test's teardown does.
        final otherRun = runTagStore(
          tag: _tag,
          api: 1,
          folder: '${other.path}/store',
          seed: 201,
          count: _split,
          first: 0,
          stack: 'chunked64',
          environment: {'CELLAR_COMPAT_MIX': 'chunk64'},
        );
        // Wait until the other run's process exists, so the teardown below hits it.
        for (var i = 0; i < 300; i++) {
          if ((await _processesNaming(other.path)).isNotEmpty) break;
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
        expect(
          await _processesNaming(other.path),
          isNotEmpty,
          reason: 'the other run never started',
        );
        // This test's teardown, scoped to its own folder: it has no run of its own.
        await killRunningTagProcesses(under: mine.path);
        final run = await otherRun;
        expect(run.answers, hasLength(_split));
      },
      tags: 'cross-version',
      timeout: t(60),
    );
  });
}

/// The adapter names a 1.0.0 failure by its type. A move whose source is a
/// zero-byte encrypted object fails in the read of the source (1.0.0's
/// `EncryptedBackend.copy` reads it, encrypted_backend.dart:411, and the read throws
/// `CorruptedFileError` at :538). The destination's conflict does not change that.
void _registerAdapterTests() {
  group('the adapter names a 1.0.0 failure by its type', () {
    test(
      'a move from a zero-byte encrypted object onto a key with children is '
      'CorruptedFileError, not a key conflict',
      () async {
        final scratch =
            Platform.environment['CELLAR_COMPAT_SCRATCH'] ??
            (throw StateError(
              'set CELLAR_COMPAT_SCRATCH to a folder for the temp packages',
            ));
        final root = Directory(scratch).absolute.createTempSync('adapter_map_');
        addTearDown(() => killRunningTagProcesses(under: root.path));
        addTearDown(() => root.deleteSync(recursive: true));
        // Seed 304's ops 15, 17, 38, 43 and 57: K1 and K1/k-2 exist, x_y is written and
        // then zero-byte, and the move is onto K1.
        final run = await runTagStore(
          tag: _tag,
          api: 1,
          folder: '${root.path}/store',
          seed: 304,
          count: 58,
          first: 0,
          stack: 'chunkedEncrypted',
          environment: {
            'CELLAR_COMPAT_MIX': 'chunkEnc',
            'CELLAR_COMPAT_SELECT': '15,17,38,43,57',
          },
        );
        expect(
          [for (final a in run.answers) a.text],
          ['ok', 'ok', 'ok', 'ok', 'error CorruptedFileError'],
        );
      },
      tags: 'cross-version',
      timeout: t(60),
    );
  });
}

/// The op a select token names: an index of the seed's ops, or `copy:<from>:<to>`,
/// `move:<from>:<to>` or `read:<key>` (tool/compat/runner/bin/run.dart.in).
Op _opOfToken(String token, List<Op> ops) {
  if (token.startsWith('copy:')) {
    final p = token.split(':');
    return CopyOp(p[1], p[2]);
  }
  if (token.startsWith('move:')) {
    final p = token.split(':');
    return MoveOp(p[1], p[2]);
  }
  if (token.startsWith('read:')) return ReadOp(token.substring('read:'.length));
  return ops[int.parse(token)];
}

/// Runs [tokens] of [seed] in order on 1.0.0 under [stack], and applies the same ops to
/// the model through [stack]'s table. Returns each op where the two answers differ.
Future<List<String>> _tableDiffs({
  required int seed,
  required String stack,
  required List<String> tokens,
}) async {
  final scratch =
      Platform.environment['CELLAR_COMPAT_SCRATCH'] ??
      (throw StateError(
        'set CELLAR_COMPAT_SCRATCH to a folder for the temp packages',
      ));
  final root = Directory(scratch).absolute.createTempSync('table_cond_');
  try {
    final ops = generateOps(seed, 200, mix: opMixOf(1, stack, seed));
    final sequence = [for (final token in tokens) _opOfToken(token, ops)];
    final run = await runTagStore(
      tag: _tag,
      api: 1,
      folder: '${root.path}/store',
      seed: seed,
      count: 200,
      first: 0,
      stack: stack,
      environment: {
        'CELLAR_COMPAT_MIX': mixNameOf(1, stack, seed),
        'CELLAR_COMPAT_SELECT': tokens.join(','),
      },
    );
    final model = ModelStore(defects: api1KnownDefectsFor(stack));
    final diffs = <String>[];
    for (var i = 0; i < sequence.length; i++) {
      final expected = model.apply(sequence[i]).text;
      final actual = run.answers[i].text;
      if (expected != actual) {
        diffs.add(
          'op $i ${sequence[i].describe()}: the table says "$expected", '
          '1.0.0 answers "$actual"',
        );
      }
    }
    return diffs;
  } finally {
    await killRunningTagProcesses(under: root.path);
    root.deleteSync(recursive: true);
  }
}

/// One test per condition: the shortest sequence that shows it, on 1.0.0, must agree
/// with the table of the stack it is shown on. Each names its 1.0.0 source.
void _registerConditionTests() {
  group('the table agrees with 1.0.0 on each condition\'s shortest sequence', () {
    void condition(String name, int seed, String stack, List<String> tokens) {
      test(
        name,
        () async {
          expect(
            await _tableDiffs(seed: seed, stack: stack, tokens: tokens),
            isEmpty,
          );
        },
        tags: 'cross-version',
        timeout: t(60),
      );
    }

    // D2: a copy or move from a source with no sidecar keeps the destination's
    // metadata (file_system_backend_native.dart:333-342 copies the sidecar only when
    // the source has one). The encrypted copy re-encrypts with the source's metadata
    // instead (encrypted_backend.dart:408-448).
    condition(
      'D2 plain: a move from a sidecar-less source keeps the destination',
      107,
      'plain',
      ['45', '94', '106', '70'],
    );
    condition(
      'D2 encrypted: the destination takes the source metadata',
      107,
      'encrypted',
      ['45', '94', '106', '70'],
    );
    condition(
      'D2 chunkedEncrypted: the destination takes the source metadata',
      107,
      'chunkedEncrypted',
      ['45', '94', '106', '70'],
    );

    // D4: a zero-byte encrypted object is unreadable (encrypted_backend.dart:538).
    condition(
      'D4 chunkedEncrypted: a zero-byte write without a conflict',
      303,
      'chunkedEncrypted',
      ['21', '22'],
    );
    condition(
      'D4 chunkedEncrypted: a zero-byte write that conflicts is unreadable',
      303,
      'chunkedEncrypted',
      ['10', '21', '22'],
    );
    condition(
      'D4 chunkedEncrypted: a copy whose source is zero-byte',
      303,
      'chunkedEncrypted',
      ['21', 'copy:a:q', 'read:q'],
    );
    condition(
      'D4 chunkedEncrypted: a move whose source is zero-byte',
      303,
      'chunkedEncrypted',
      ['21', 'move:a:q', 'read:q'],
    );

    // D4 on the flat stack, and a conflicting destination: the read of the zero-byte
    // source fails before the destination is touched (encrypted_backend.dart:411 reads
    // the source; :538 throws). Seed 7's ops 9 (k1/x.y, zero bytes: k1 is a folder),
    // 50 (a/b_d, zero bytes) and 63 (copy a/b_d k1).
    condition(
      'D4 encrypted: a copy from a zero-byte source onto a conflicting key',
      7,
      'encrypted',
      ['9', '50', '63'],
    );

    // D1: a write, copy or move onto a bare folder left by deletes is refused. Seed 2's
    // ops 4 (write a/b/c), 17 (delete a/b/c) and 26 (a write to a folder of it).
    // delete leaves the folders: file_system_backend_native.dart:245-249.
    condition(
      'D1 plain: a write onto a bare folder left by a delete is refused',
      2,
      'plain',
      ['4', '17', '26'],
    );
    condition(
      'D1 encrypted: a write onto a bare folder left by a delete is refused',
      2,
      'encrypted',
      ['4', '17', '26'],
    );
    condition(
      'D1 chunked: a write onto a bare folder is accepted (the chunk layer keeps no folders)',
      2,
      'chunked',
      ['4', '17', '26'],
    );
    condition(
      'D1 chunkedEncrypted: a write onto a bare folder is accepted',
      2,
      'chunkedEncrypted',
      ['4', '17', '26'],
    );

    // D5: a copy or move from a missing source leaves the destination's folders, so a
    // later write to one of their names is refused (file_system_backend_native.dart
    // copy, lines 336-337). Seed 2's ops 1 (copy of a missing source to a/b/c) and 15.
    condition(
      'D5 plain: a copy from a missing source leaves folders',
      2,
      'plain',
      ['1', '15'],
    );
    condition(
      'D5 encrypted: a copy from a missing source leaves no folders',
      2,
      'encrypted',
      ['1', '15'],
    );
    condition(
      'D5 chunked: a copy from a missing source leaves no folders',
      2,
      'chunked',
      ['1', '15'],
    );
    condition(
      'D5 chunkedEncrypted: a copy from a missing source leaves no folders',
      2,
      'chunkedEncrypted',
      ['1', '15'],
    );

    // D3: a write below or above an object is accepted by the chunk layer.
    condition(
      'D3 chunkedEncrypted: a conflicting write is accepted',
      303,
      'chunkedEncrypted',
      ['10', '21'],
    );
  });
}

/// The committed states of `old_states_battery.dart` are what the release's
/// real code leaves.
void _registerOldStatesTest() {
  test(
    'the committed old states are what $_tag makes',
    () async {
      final root = Directory(
        Platform.environment['CELLAR_COMPAT_SCRATCH'] ??
            (throw StateError(
              'set CELLAR_COMPAT_SCRATCH to a folder for the temp packages',
            )),
      ).absolute.createTempSync('old_states_');
      addTearDown(() => root.deleteSync(recursive: true));
      addTearDown(() => killRunningTagProcesses(under: root.path));
      expect(
        withoutClock(encodeOldStates(await makeOldStates(_tag, root.path))),
        withoutClock(File(oldStatesPath).readAsStringSync()),
        reason: 'tool/compat/make_old_states.dart writes the file again',
      );
    },
    tags: 'cross-version',
    timeout: t(60),
  );
}

void registerCompatCrossVersionTests() {
  _registerOldStatesTest();
  _registerConditionTests();
  _registerAdapterTests();
  _registerKillTests();
  // Each stack runs the seeds the plan gives it. A single run is picked by name.
  group('cross-version: $_tag writes, today continues', () {
    for (final stack in _stacks) {
      for (final seed in stackSeeds[stack]!) {
        test(
          'seed $seed: $_tag writes ops 0 to ${_split - 1}, today reads them and '
          'continues to ${_total - 1}, $stack stack',
          () => _runStack(seed, stack),
          tags: 'cross-version',
          timeout: t(60),
        );
      }
    }
  });
}
