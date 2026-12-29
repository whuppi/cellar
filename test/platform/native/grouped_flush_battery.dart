/// Flushes that wait for the disk together share one call to the device: each
/// request keeps its own answer and its own level, and nobody waits for company.
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:cellar/src/backends/file_system/os/grouped_flush.dart';
import 'package:cellar/src/backends/file_system/os/helper_isolate.dart';
import 'package:cellar/src/backends/file_system/os/shared/darwin/apple_flush.dart';
import 'package:cellar/src/backends/file_system/os/shared/darwin/xnu_fcntl_sync.dart';
import 'package:cellar/src/backends/file_system/os/shared/unix/unix_sync.dart';
import 'package:cellar/src/contract/durability.dart';
import 'package:cellar/src/foundation/event_loop/event_loop.dart';
import 'package:cellar/src/foundation/key_hash.dart';
import 'package:test/test.dart';

import '../../harness/temp_dir.dart';
import '../../harness/timeouts.dart';
import '../../harness/volatile_file_system.dart';

/// A helper in the test's own isolate, so that its calls can be counted: one
/// call at a time, in order, each many turns after it was asked for, as a disk
/// answers.
final class _Here implements HelperIsolate {
  Future<void> _last = Future.value();

  @override
  Future<R> run<R>(R Function() call) {
    final answer = _last.then((_) async {
      for (var i = 0; i < 1000; i++) {
        await eventLoopTurn();
      }
      return call();
    });
    _last = answer.then((_) {}, onError: (_) {});
    return answer;
  }

  @override
  void acquire() {}

  @override
  Future<void> release() async {}

  @override
  Future<void> killForTesting() async {}
}

const _eio = (message: 'the device failed', code: 5);
const _noFull = (message: 'no full flush here', code: 45);

/// The system's calls, written down.
final class _Calls implements AppleFlushCalls {
  final List<String> made = [];
  final Set<String> missing = {};
  final Map<int, String> _open = {};
  int _next = 1;

  /// What the device's call of a level answers, null for a success.
  final Map<UnixSync, LevelFailure> fails = {};

  int get openNow => _open.length;
  int count(String name) => made.where((c) => c.startsWith(name)).length;

  @override
  int open(String path) {
    if (missing.contains(path)) {
      throw PathNotFoundException(path, const OSError('none', 2));
    }
    _open[_next] = path;
    return _next++;
  }

  @override
  void fsync(int descriptor, String path) => made.add('fsync $path');

  @override
  int deviceOf(int descriptor, String path) =>
      path.startsWith('/other/') ? 2 : 1;

  @override
  LevelFailure? sync(int descriptor, UnixSync level) {
    made.add(
      '${level == UnixSync.fullFsync ? 'full' : 'barrier'} '
      '${_open[descriptor]}',
    );
    return fails[level];
  }

  @override
  void close(int descriptor) => _open.remove(descriptor);
}

/// A fake disk whose flushes go through the group, with every call counted.
final class _CountingDisk extends VolatileFileSystem {
  final _Calls device = _Calls();
  late final AppleFlush _flush = AppleFlush(_Here(), calls: device);
  int flushes = 0;

  @override
  Future<void> flush({
    required List<String> files,
    required List<String> folders,
    required Durability level,
  }) {
    flushes++;
    return _flush.flush(files: files, folders: folders, level: level);
  }
}

FlushJob _job(List<String> paths, [UnixSync level = UnixSync.fullFsync]) =>
    (files: paths, folders: const [], level: level);

const _relaxed = UnixSync.barrierFsync;

void registerGroupedFlushTests() {
  group('flushes that wait together', () {
    test('32 strict writes at once make a handful of calls to the device', () async {
      // Nothing here waits for a real disk or a timer, so every run groups the
      // same: a fake disk, and two stores with one key on each of their sixteen
      // stripes, since a write polls for a stripe that another holds.
      final disk = _CountingDisk();
      final stores = [
        for (final root in ['/a', '/b'])
          fileSystemBackendWithSeams(
            root,
            os: disk,
            durability: Durability.strict,
          ),
      ];
      final keys = <int, String>{};
      for (var i = 0; keys.length < 16; i++) {
        keys.putIfAbsent(keyHash('k$i') & 15, () => 'k$i');
      }
      for (final store in stores) {
        await store.write('first', Uint8List(1));
      }
      final before = disk.device.count('full');
      final flushes = disk.flushes;
      await Future.wait([
        for (final store in stores)
          for (final key in keys.values) store.write(key, Uint8List(10)),
      ]);
      final made = disk.device.count('full') - before;
      for (final store in stores) {
        await store.dispose();
      }
      expect(disk.flushes - flushes, 96, reason: 'three for each write');
      expect(made, inInclusiveRange(1, 8), reason: '96 without the group');
      expect(disk.device.count('barrier'), 0);
      expect(disk.device.openNow, 0);
    });

    test('a write whose folder is gone fails alone', () async {
      final calls = _Calls()..missing.add('/s/gone/a');
      final flush = AppleFlush(_Here(), calls: calls);
      Future<Object?> ask(List<String> paths) async {
        try {
          await flush.flush(
            files: paths,
            folders: const [],
            level: Durability.strict,
          );
          return null;
        } catch (error) {
          return error;
        }
      }

      final answers = await Future.wait([
        ask(['/s/0']),
        ask(['/s/1']),
        ask(['/s/2', '/s/gone/a', '/s/never']),
        ask(['/s/3']),
      ]);
      expect(answers[0], isNull);
      expect(answers[1], isNull);
      expect(
        answers[2],
        isA<PathNotFoundException>().having((e) => e.path, 'path', '/s/gone/a'),
      );
      expect(answers[3], isNull);
      expect(calls.made, [
        // The first goes at once, alone.
        'full /s/0',
        'fsync /s/1', 'fsync /s/2', 'full /s/3',
      ]);
      expect(calls.openNow, 0);
    });

    test('one that is alone makes the calls of one', () {
      final calls = _Calls();
      expect(
        flushGroupNow([
          _job(['/a', '/b', '/c']),
        ], calls),
        [null],
      );
      expect(calls.made, ['fsync /a', 'fsync /b', 'full /c']);
      expect(calls.openNow, 0);
    });

    test('each device gets one call, on its own last path', () {
      final calls = _Calls();
      final jobs = [
        _job(['/a', '/other/a']),
        _job(['/b'], _relaxed),
        _job(['/other/b'], _relaxed),
      ];
      expect(flushGroupNow(jobs, calls), [null, null, null]);
      expect(calls.made, [
        'fsync /a',
        'fsync /other/a',
        'fsync /b',
        'full /b',
        'full /other/b',
      ]);
      expect(calls.openNow, 0);
    });

    test(
      'a relaxed one gets a barrier where no strict one asks its device',
      () {
        final calls = _Calls();
        final jobs = [
          _job(['/other/a']),
          _job(['/b'], _relaxed),
        ];
        expect(flushGroupNow(jobs, calls), [null, null]);
        expect(calls.made, ['fsync /other/a', 'full /other/a', 'barrier /b']);
      },
    );

    test('a relaxed one never waits for a full flush that nobody in its own '
        'group asked for', () async {
      final calls = _Calls();
      final flush = AppleFlush(_Here(), calls: calls);
      final done = <String>[];
      Future<void> ask(String path, Durability level) => flush
          .flush(files: [path], folders: const [], level: level)
          .then((_) => done.add('$path after ${calls.count('full')} full'));
      final first = ask('/r0', Durability.relaxed);
      final group = [
        ask('/r1', Durability.relaxed),
        ask('/r2', Durability.relaxed),
      ];
      // Asked for while the relaxed two are with the disk.
      final later = Future.wait(group).then((_) {});
      await first;
      final strict = ask('/s', Durability.strict);
      await later;
      expect(done, [
        '/r0 after 0 full',
        '/r1 after 0 full',
        '/r2 after 0 full',
      ]);
      await strict;
      expect(calls.made, [
        'barrier /r0',
        'fsync /r1',
        'barrier /r2',
        'full /s',
      ]);
    });

    test('where the volume has no full flush, the strict ones fail with its '
        'answer and the relaxed ones get their barrier', () {
      final calls = _Calls()..fails[UnixSync.fullFsync] = _noFull;
      final jobs = [
        _job(['/a'], _relaxed),
        _job(['/b']),
        _job(['/c'], _relaxed),
      ];
      final failures = flushGroupNow(jobs, calls);
      expect(failures[0], isNull);
      expect(failures[2], isNull);
      expect(failures[1]!.osError!.errorCode, 45);
      expect(failures[1]!.path, '/b');
      expect(calls.made, ['fsync /a', 'fsync /b', 'full /c', 'barrier /c']);
    });

    test('a full flush that fails for another reason fails every request of '
        'its device, with no second call', () {
      final calls = _Calls()..fails[UnixSync.fullFsync] = _eio;
      final jobs = [
        _job(['/a'], _relaxed),
        _job(['/b']),
        _job(['/other/c'], _relaxed),
      ];
      final failures = flushGroupNow(jobs, calls);
      expect([for (final f in failures) f?.path], ['/a', '/b', null]);
      expect([for (final f in failures) f?.osError?.errorCode], [5, 5, null]);
      expect(calls.made, [
        'fsync /a',
        'fsync /b',
        'full /b',
        'barrier /other/c',
      ]);
      expect(calls.openNow, 0);
    });

    test('a barrier that fails fails every request of its device', () {
      final calls = _Calls()..fails[_relaxed] = _eio;
      final jobs = [
        _job(['/a'], _relaxed),
        _job(['/b'], _relaxed),
      ];
      expect(flushGroupNow(jobs, calls), everyElement(isNotNull));
      expect(calls.count('barrier'), 1);
    });

    test('one that is asked for goes at once, and those that wait go as one '
        'group in their order', () async {
      final groups = <List<int>>[];
      final gates = <Completer<void>>[];
      final flush = GroupedFlush<int>((jobs) async {
        groups.add(jobs);
        gates.add(Completer());
        await gates.last.future;
        if (jobs.contains(9)) throw StateError('the helper ended');
        return [for (final _ in jobs) null];
      });
      final first = flush.add(1);
      expect(groups, [
        [1],
      ], reason: 'it waits for no company');
      final waiting = [flush.add(2), flush.add(3)];
      await eventLoopTurn();
      expect(groups, hasLength(1));
      gates[0].complete();
      await first;
      await eventLoopTurn();
      expect(groups.last, [2, 3]);
      final ended = expectLater(flush.add(9), throwsStateError);
      gates[1].complete();
      await Future.wait(waiting);
      await eventLoopTurn();
      gates[2].complete();
      await ended;
      final again = flush.add(4);
      gates[3].complete();
      await again;
    });

    test('the calls of macOS flush a group on the real disk', () async {
      final root = await makeTempDir('grouped_real_');
      addTearDown(() => deleteTempDir(root));
      final files = [for (var i = 0; i < 4; i++) '${root.path}/$i'];
      for (final file in files) {
        File(file).writeAsStringSync(file);
      }
      const calls = XnuFlushCalls();
      final failures = flushGroupNow([
        _job([files[0], files[1]], _relaxed),
        _job([files[2]]),
        _job(['${root.path}/none']),
        (files: [files[3]], folders: [root.path], level: _relaxed),
      ], calls);
      expect(
        [for (final f in failures) f?.osError?.errorCode],
        [null, null, 2, null],
      );
    }, skip: Platform.isMacOS || Platform.isIOS ? null : 'the Apple calls');

    test('a power cut at every step of a group leaves every file whole, and '
        'what a strict request flushed stored', () async {
      final olds = Uint8List.fromList(List.filled(7, 1));
      final news = Uint8List.fromList(List.filled(5, 2));
      const levels = {
        'first': Durability.strict,
        'relaxed': Durability.relaxed,
        'strict': Durability.strict,
      };
      // The steps of a commit, whole stores at once having too many states to
      // list: a temp, its flush, its rename, the flush of the folder.
      Future<(int, List<int>)> cutAt(int? point) async {
        final disk = VolatileFileSystem(flushModel: FlushModel.barrier)
          ..groupsFlushes = true;
        await disk.createFolder('/d');
        for (final name in levels.keys) {
          await disk.writeFile('/d/$name', olds);
        }
        disk.settle();
        final before = disk.mutations;
        if (point != null) disk.failAt(point);
        final returned = <String>{};
        Future<void> commit(String name, Durability level) async {
          try {
            final temp = '/d/$name.temp';
            await disk.writeFile(temp, news);
            await disk.flush(files: [temp], folders: const [], level: level);
            await disk.renameOver(temp, '/d/$name');
            await disk.flush(files: const [], folders: ['/d'], level: level);
            returned.add(name);
          } on SimulatedCrash {
            // The process is gone.
          }
        }

        await Future.wait([
          for (final MapEntry(key: name, value: level) in levels.entries)
            commit(name, level),
        ]);
        final steps = disk.mutations - before;
        for (final left in disk.differentCrashStates()) {
          for (final MapEntry(key: name, value: level) in levels.entries) {
            final body = await left.readFile('/d/$name');
            final reason = '$name after a cut at $point';
            expect(body, anyOf(equals(olds), equals(news)), reason: reason);
            if (level == Durability.strict && returned.contains(name)) {
              expect(body, news, reason: '$reason, and it returned');
            }
          }
        }
        if (point == null) expect(returned, hasLength(levels.length));
        return (steps, disk.flushGroups);
      }

      final (steps, groups) = await cutAt(null);
      expect(groups, contains(greaterThan(1)), reason: 'some were grouped');
      for (var point = 1; point <= steps; point++) {
        await cutAt(point);
      }
    }, timeout: t(60));
  });
}
