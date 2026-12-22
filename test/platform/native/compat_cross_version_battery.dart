// vm-only: a store written by release v1.0.0's real code, under each of three
// stacks, is continued by today's code, and the combined run agrees with the model
// over all 300 ops. Tagged `cross-version`: `make test-cross-version` runs it;
// `make check` does not.
//
// The stacks are the ones a 1.0.0 app opens (`tool/compat/runner/open_api_1`):
// `plain` (Cellar over a file system folder), `chunked` (ChunkedBackend over it)
// and `encrypted` (Cellar's encryption layer over it). Today's side opens the same
// folder the way docs/MIGRATION.md tells a 1.0.0 app to open it after upgrading:
// `plain` by `Cellar.withBackends` over `FileSystemBackend`; `chunked` by
// `ChunkedBackendUpgrade(oldStore:, current:)`, both over that folder; `encrypted`
// by `Cellar.withBackends` with `encryption:` over `FileSystemBackend`.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart';
import 'package:test/test.dart';

import '../../../tool/compat/api_1/known_defects.dart';
import '../../../tool/compat/api_2/adapter.dart';
import '../../../tool/compat/api_2/encryptor.dart';
import '../../../tool/compat/core/dump.dart';
import '../../../tool/compat/core/model.dart';
import '../../../tool/compat/core/ops.dart';
import '../../../tool/compat/core/run.dart';
import '../../../tool/compat/core/test_encryptor.dart';
import '../../../tool/compat/core/text.dart';
import '../../../tool/compat/native/cross_version.dart';
import '../../harness/fake_encryptor.dart';
import '../../harness/timeouts.dart';
import 'compat_driver_native.dart';

/// The release whose code writes the first half.
const String _tag = 'v1.0.0';

/// The ops the release writes: 0 to 149. Today's code continues from 150.
const int _split = 150;
const int _total = 300;

/// The stacks the battery runs, each on every seed.
const List<String> _stacks = ['plain', 'chunked', 'encrypted'];

String _replay(int seed, String stack) =>
    'CELLAR_COMPAT_SEEDS=$seed dart test '
    'test/runners/native_file_system_runner_test.dart -n "$stack stack"';

/// Today's cellar over the release's folder under [stack], and every backend the
/// battery constructed for it, outermost first. A decorator never disposes what it
/// wraps, so the caller disposes each one in this list.
(Cellar, List<StorageBackend>) _todayCellar(String stack, String folder) {
  final bucket = '$folder/default';
  switch (stack) {
    case 'plain':
      final backend = FileSystemBackend(bucket);
      return (
        Cellar.withBackends({'default': backend}, defaultBucket: 'default'),
        [backend],
      );
    case 'chunked':
      final oldStore = FileSystemBackend(bucket);
      final current = FileSystemBackend(bucket);
      final backend = ChunkedBackendUpgrade(
        oldStore: oldStore,
        current: current,
      );
      return (
        Cellar.withBackends({'default': backend}, defaultBucket: 'default'),
        [backend, oldStore, current],
      );
    case 'encrypted':
      final backend = FileSystemBackend(bucket);
      return (
        Cellar.withBackends(
          {'default': backend},
          defaultBucket: 'default',
          encryption: CellarEncryption(
            encryptor: const TestObjectEncryptorV2(),
            keyResolver: const FixedKeyResolver(testEncryptionKey),
          ),
        ),
        [backend],
      );
    default:
      throw ArgumentError('stack $stack is not defined');
  }
}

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
  try {
    final folder = '${root.path}/store';
    final ops = generateOps(seed, _total);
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
    final (cellar, backends) = _todayCellar(stack, folder);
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

void registerCompatCrossVersionTests() {
  final seeds = compatSeedsFromEnvironment();
  group('cross-version: $_tag writes, today continues', () {
    for (final stack in _stacks) {
      for (final seed in seeds) {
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
