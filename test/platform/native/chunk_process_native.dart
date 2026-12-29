/// The chunk layer over real processes on one real folder. A helper process
/// (test/harness/chunk_upgrade_worker.dart) holds a drain or a stream at a named
/// point and says so on stdout; this process works on the same keys, and a
/// SIGKILL ends the helper where it stands. VM only: the native suite starts
/// processes, as the lock battery does.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:cellar/backend.dart' show KeyLockSpace;
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:cellar/src/decorators/chunked_upgrade/chunked_backend_upgrade.dart'
    show ChunkedBackendUpgrade, chunkedBackendUpgradeDrained;
import 'package:test/test.dart';

import '../../batteries/chunk_drain_race_battery.dart'
    show keysOf, writeOldTwoChunks;
import '../../harness/step_log.dart';
import '../../harness/temp_dir.dart';
import '../../harness/timeouts.dart';

/// The longest any step waits: under the lock wait of 30 s, so a lock that a
/// dead process still held would fail the step.
const _bound = Duration(seconds: 10);

final List<_Child> _children = [];

/// A helper process, with its stdout read line by line.
final class _Child {
  _Child(this.process)
    : _lines = StreamIterator(
        process.stdout.transform(utf8.decoder).transform(const LineSplitter()),
      ) {
    unawaited(process.exitCode.then((_) => _ended = true));
  }

  final Process process;
  final StreamIterator<String> _lines;
  bool _ended = false;

  /// Starts the helper with [args], the mode and the folder.
  static Future<_Child> start(List<String> args) async {
    final config = await Isolate.packageConfig;
    final process = await Process.start(Platform.resolvedExecutable, [
      '--packages=${config!.toFilePath()}',
      '${Directory.current.path}/test/harness/chunk_upgrade_worker.dart',
      ...args,
    ]);
    final child = _Child(process);
    _children.add(child);
    return child;
  }

  /// Reads the helper's lines up to the first one that starts with [prefix],
  /// and answers that line.
  Future<String> expectSays(String prefix) async {
    while (true) {
      final more = await _lines.moveNext().boundedStep(
        _bound,
        'the helper says $prefix',
      );
      expect(more, isTrue, reason: 'the helper ended before it said $prefix');
      if (_lines.current.startsWith(prefix)) return _lines.current;
    }
  }

  /// Sends one line to the helper's stdin: it is the word the helper waits for.
  Future<void> send(String line) async {
    process.stdin.writeln(line);
    await process.stdin.flush();
  }

  /// Answers the helper's exit code once it has ended.
  Future<int> exited() =>
      process.exitCode.boundedStep(_bound, 'the helper is ended');

  /// Ends the helper with SIGKILL, which on Windows is the same call. Answers
  /// the exit code.
  Future<int> killProcess() async {
    Process.killPid(process.pid, ProcessSignal.sigkill);
    return exited();
  }

  /// Ends the helper that is still running, after a test.
  Future<void> stop() async {
    if (_ended) return;
    await killProcess();
  }
}

/// One instance over the folder: the old layout and the current store are one
/// backend, as they are for a folder that was both.
typedef _Instance = ({ChunkedBackendUpgrade up, FileSystemBackend store});

Future<_Instance> _open(String path) async {
  final store = FileSystemBackend(path);
  final up = ChunkedBackendUpgrade(
    oldStore: store,
    current: store,
    // What the drain left, and why: a failed test shows it.
    onNotice: (notice) => printOnFailure('the layer tells: ${notice.message}'),
  );
  return (up: up, store: store);
}

/// Completes when nobody else holds [key] in [space]. Windows frees the locks of
/// a process that was killed some time after its end, and a drain passes a held
/// key by, so a test waits for the lock before it asks for what the drain left.
Future<void> _comesFree(_Instance mine, String key, KeyLockSpace space) async {
  final lock = await mine.store.capabilities.keyLocks!
      .take(key, space, exclusive: true, wait: true)
      .boundedStep(_bound, 'the ${space.name} lock of $key comes free');
  await lock!.release();
}

Future<void> _sweep(_Instance mine) => mine.up.capabilities.leftovers!
    .sweep()
    .boundedStep(_bound, 'the sweep ends');

Future<void> _close(_Instance instance) async {
  await instance.up.dispose();
  await instance.store.dispose();
}

/// Every key of the folder as its store lists it, with no instance's hiding.
Future<List<String>> _rawKeys(String path) async {
  final store = FileSystemBackend(path);
  try {
    return await keysOf(store);
  } finally {
    await store.dispose();
  }
}

/// The old layout's own names in [keys]: chunks, manifests and their records.
List<String> _oldNames(List<String> keys) => [
  for (final key in keys)
    if (key.contains('__')) key,
];

Future<void> _changeKey(ChunkedBackendUpgrade up, String name) =>
    switch (name) {
      'delete' => up.delete('k'),
      'write' => up.write('k', Uint8List.fromList([9, 9])),
      _ => up.replaceMetadata('k', metadata: {'m': 'new'}),
    };

void registerChunkProcessTests() {
  group('a change of a key waits for a process that is moving it', () {
    late Directory root;

    setUp(() async {
      root = await makeTempDir('chunk_process_');
    });

    tearDown(() async {
      for (final child in _children) {
        await child.stop();
      }
      _children.clear();
      await root.delete(recursive: true);
    });

    for (final name in ['delete', 'write', 'replaceMetadata']) {
      test('$name of a key waits until a process paused before its copy has '
          'copied it, and the key ends as the change leaves it', () async {
        final store = FileSystemBackend(root.path);
        await writeOldTwoChunks(store, 'k', 0);
        await store.dispose();
        final helper = await _Child.start(['move', root.path, 'before-copy']);
        await helper.expectSays('at before-copy');
        final mine = await _open(root.path);
        await chunkedBackendUpgradeDrained(mine.up)
            .boundedStep(_bound, 'this instance drains past the paused key');
        // The helper's drain holds the key's change lock, so this change waits
        // for it. The waiting is proved by the end state: if the change ran
        // first, the helper's copy would land after it and the key would hold
        // the old bytes again.
        final change = _changeKey(mine.up, name);
        await helper.send('go');
        await change.boundedStep(_bound, 'the change of the key');
        await helper.expectSays('drained');
        expect(await helper.exited(), 0);
        await _close(mine);
        final reopened = await _open(root.path);
        await chunkedBackendUpgradeDrained(reopened.up);
        switch (name) {
          case 'delete':
            expect(await reopened.up.exists('k'), isFalse);
          case 'write':
            expect(await reopened.up.read('k'), [9, 9]);
          default:
            expect((await reopened.up.head('k'))!.metadata, {'m': 'new'});
            expect(await reopened.up.read('k'), [1, 2, 3, 4]);
        }
        await _close(reopened);
        expect(_oldNames(await _rawKeys(root.path)), isEmpty);
      }, timeout: t(30));
    }
  });

  group('a process that holds a stream of an old object', () {
    late Directory root;

    setUp(() async {
      root = await makeTempDir('chunk_process_');
      final store = FileSystemBackend(root.path);
      await writeOldTwoChunks(store, 'a', 0);
      await writeOldTwoChunks(store, 'k', 0);
      await store.dispose();
    });

    tearDown(() async {
      for (final child in _children) {
        await child.stop();
      }
      _children.clear();
      await root.delete(recursive: true);
    });

    test('is not blocked by another process that moves, replaces and deletes '
        'its key, and reads the whole old body', () async {
      final holder = await _Child.start(['stream', root.path]);
      await holder.expectSays('held');
      final mine = await _open(root.path);
      await chunkedBackendUpgradeDrained(mine.up)
          .boundedStep(_bound, 'this instance drains past the held key');
      expect(await mine.up.read('k'), [1, 2, 3, 4]);
      await mine.up
          .replaceMetadata('k', metadata: {'m': 'new'})
          .boundedStep(
            _bound,
            'the replace returns while the stream is paused',
          );
      expect((await mine.up.head('k'))!.metadata, {'m': 'new'});
      await mine.up
          .delete('k')
          .boundedStep(_bound, 'the delete returns while the stream is paused');
      expect(await mine.up.exists('k'), isFalse);
      await _close(mine);

      await holder.send('rest');
      expect(await holder.expectSays('bytes '), 'bytes 1,2,3,4');
      await holder.expectSays('done');
      expect(await holder.exited(), 0);
      expect(_oldNames(await _rawKeys(root.path)), isEmpty);
    }, timeout: t(30));

    test(
      'is killed after another process deleted its key: its locks come free, '
      'and a sweep after that removes the chunks it pinned',
      () async {
        final holder = await _Child.start(['stream', root.path]);
        await holder.expectSays('held');
        final deleting = await _open(root.path);
        await chunkedBackendUpgradeDrained(deleting.up)
            .boundedStep(_bound, 'this instance drains past the held key');
        await deleting.up.delete('k');
        await _close(deleting);
        expect(
          _oldNames(await _rawKeys(root.path))
              .where((k) => k.startsWith('k__')),
          isNotEmpty,
          reason: 'the live stream keeps the chunks of its object',
        );
        await holder.killProcess();
        final mine = await _open(root.path);
        await chunkedBackendUpgradeDrained(mine.up)
            .boundedStep(_bound, 'the open drains once the holder is dead');
        expect(await mine.up.read('a'), [1, 2, 3, 4]);
        expect(await mine.up.exists('k'), isFalse);
        // The holder had the change of a, and pinned k.
        await _comesFree(mine, 'a', KeyLockSpace.change);
        await _comesFree(mine, 'k', KeyLockSpace.pins);
        await _sweep(mine);
        await _close(mine);
        expect(_oldNames(await _rawKeys(root.path)), isEmpty);
      },
      timeout: t(30),
    );
  });

  group('a process killed during its move', () {
    for (final point in ['before-copy', 'after-copy', 'after-record']) {
      test(
        'killed at $point: the key reads whole at once, the lock comes free, '
        'and a sweep after that leaves no old record',
        () async {
          final root = await makeTempDir('chunk_process_');
          try {
            final store = FileSystemBackend(root.path);
            await writeOldTwoChunks(store, 'k', 0);
            await store.dispose();
            final helper = await _Child.start(['move', root.path, point]);
            await helper.expectSays('at $point');
            await helper.killProcess();

            final mine = await _open(root.path);
            await chunkedBackendUpgradeDrained(mine.up)
                .boundedStep(_bound, 'the open drains at once');
            expect(
              await mine.up.read('k').boundedStep(_bound, 'the key is read'),
              [1, 2, 3, 4],
            );
            await mine.up
                .replaceMetadata('k', metadata: {'m': 'new'})
                .boundedStep(_bound, 'the change waits for the lock');
            await _comesFree(mine, 'k', KeyLockSpace.change);
            await _sweep(mine);
            expect((await mine.up.head('k'))!.metadata, {'m': 'new'});
            await _close(mine);

            expect(await _rawKeys(root.path), ['k']);
          } finally {
            await root.delete(recursive: true);
          }
        },
        timeout: t(30),
      );
    }
  });
}
