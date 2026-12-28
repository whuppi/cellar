/// What a filesystem bucket knows of other instances on its folder: the count
/// of commits, the order of a walk against a commit that is counted but not
/// yet visible, and what the lifecycle runner makes of both.
library;

import 'dart:async';
import 'dart:io' show FileSystemException;
import 'dart:math';
import 'dart:typed_data';

import 'package:cellar/backend.dart' show StorageScope;
import 'package:cellar/cellar.dart' show Lifecycle;
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:cellar/src/cellar/lifecycle/lifecycle_runner.dart';
import 'package:cellar/src/foundation/event_loop/event_loop.dart';
import 'package:test/test.dart';

import '../../harness/holding_disk.dart';
import '../../harness/step_log.dart';
import '../../harness/volatile_file_system.dart';

const _bound = Duration(seconds: 10);

bool _bodyTempRename(String from, String to) =>
    from.contains(FileSystemBackend.writeTempSuffix) &&
    !to.endsWith('.meta.json');

Uint8List _bytes(int length, [int value = 1]) =>
    Uint8List.fromList(List.filled(length, value));

/// The stored bytes of every object the scope lists, by a fresh walk.
Future<int> _walk(StorageScope scope) async {
  var total = 0;
  String? cursor;
  for (var i = 0; i < 10000; i++) {
    final page = await scope.listPage('', cursor: cursor, limit: 4);
    for (final entry in page.entries) {
      total += entry.storedBytes;
    }
    cursor = page.cursor;
    if (cursor == null) return total;
  }
  fail('a walk did not end');
}

void registerFileSystemOtherWritersTests() {
  group('other writers on one folder', () {
    late HoldingDisk disk;
    late FileSystemBackend a;
    late FileSystemBackend b;
    late StorageScope scopeA;
    late StorageScope scopeB;
    late LifecycleRunner runner;

    setUp(() {
      disk = HoldingDisk();
      a = fileSystemBackendWithSeams('/store', os: disk);
      b = fileSystemBackendWithSeams('/store', os: disk);
      scopeA = StorageScope(a);
      scopeB = StorageScope(b);
      runner = LifecycleRunner();
      runner.register(
        'm',
        scopeA,
        const Lifecycle(maxBytes: 1 << 30, runInterval: Duration(days: 30)),
      );
    });

    tearDown(() async {
      await runner.dispose();
      await a.dispose();
      await b.dispose();
    });

    group('the runner beside another instance', () {
      test('countBytes equals a fresh walk after every change of the other '
          'instance', () async {
        await scopeA.write('a1', _bytes(100));
        await runner
            .evaluate('m')
            .boundedStep(_bound, 'the evaluation finishes');
        expect(runner.knownBytes('m'), await _walk(scopeA));

        await b.write('b1', _bytes(50));
        expect(await runner.countBytes('m'), await _walk(scopeA));
        await b.write('a1', _bytes(200));
        expect(await runner.countBytes('m'), await _walk(scopeA));
        await b.delete('b1');
        expect(await runner.countBytes('m'), await _walk(scopeA));
        await b.write('c1', _bytes(70));
        await b.deletePrefix('');
        expect(await runner.countBytes('m'), 0);
        expect(await _walk(scopeA), 0);
      });

      test('a walk beside a commit counted but not yet visible waits for it, '
          'and countBytes then equals a fresh walk', () async {
        final held = disk.holdNextRename(_bodyTempRename);
        final write = b.write('k', _bytes(300));
        await held.reached.boundedStep(
          _bound,
          'the held call reaches its hold',
        );
        final tokenHeld = await a.capabilities.otherWriters!.commitToken();

        var ended = false;
        final walk = runner.evaluate('m').then((_) => ended = true);
        await eventLoopTurn();
        final endedBeforeRelease = ended;
        held.release();
        await Future.wait([write, walk])
            .boundedStep(_bound, 'every concurrent call finishes');
        final tokenAfter = await a.capabilities.otherWriters!.commitToken();

        final truth = await _walk(scopeA);
        expect(truth, 300);
        expect(
          await runner.countBytes('m'),
          truth,
          reason:
              'known ${runner.knownBytes('m')}; A\'s token was $tokenHeld while '
              'the commit was held and $tokenAfter after it',
        );
        expect(endedBeforeRelease, isFalse, reason: 'the walk waits');
      });

      test(
        'a walk beside this instance\'s own overwrites ends known',
        () async {
          await scopeA.write('k', _bytes(40));
          await runner
              .evaluate('m')
              .boundedStep(_bound, 'the evaluation finishes');
          await scopeA.write('k', _bytes(90));
          await scopeA.write('j', _bytes(10));
          await runner
              .evaluate('m')
              .boundedStep(_bound, 'the evaluation finishes');
          expect(runner.knownBytes('m'), 100);
        },
      );

      test('the state record of the other instance does not make the bucket '
          'unknown', () async {
        await scopeA.write('k', _bytes(40));
        await runner
            .evaluate('m')
            .boundedStep(_bound, 'the evaluation finishes');
        expect(runner.knownBytes('m'), 40);
        // The second scope's opening step is its own; the record is counted
        // after it.
        await scopeB.exists('probe');
        disk.resetCounts();

        await scopeB.writeState(_bytes(12));
        expect(await runner.countBytes('m'), 40);
        expect(
          disk.listings,
          isEmpty,
          reason: 'known is answered with no walk',
        );
      });
    });

    group('the count of commits', () {
      test(
        'own commits change no token, however many are in flight or fail',
        () async {
          final before = await a.capabilities.otherWriters!.commitToken();
          final random = Random(7);
          var failed = 0;
          final answers = <int>[];
          for (var batch = 0; batch < 25; batch++) {
            if (batch.isOdd) {
              disk.throwAt(
                1 + random.nextInt(14),
                const FileSystemException('injected'),
              );
            }
            await Future.wait([
              for (var i = 0; i < 8; i++)
                a
                    .write('k${random.nextInt(5)}', _bytes(10 + i))
                    .then<void>(
                      (_) {},
                      onError: (Object _) {
                        failed++;
                      },
                    ),
              // Marks taken while commits are in flight, or have failed.
              a.capabilities.otherWriters!.commitToken().then<void>(
                answers.add,
              ),
            ]).boundedStep(_bound, 'every concurrent call finishes');
          }
          expect(failed, greaterThan(0), reason: 'some commits failed');
          expect(answers.toSet(), {before}, reason: 'no token changed');
          expect(await a.capabilities.otherWriters!.commitToken(), before);

          // The control: a commit of the other instance changes the token.
          await b.write('other', _bytes(5));
          expect(
            await a.capabilities.otherWriters!.commitToken(),
            isNot(before),
          );
        },
      );

      test('the state record does not count', () async {
        await a.write('k', _bytes(5));
        final token = await a.capabilities.otherWriters!.commitToken();
        await scopeB.writeState(_bytes(12));
        expect(await a.capabilities.otherWriters!.commitToken(), token);
        await b.write('o', _bytes(1));
        expect(await a.capabilities.otherWriters!.commitToken(), isNot(token));
      });

      test(
        'a bucket folder that does not exist answers 0 and is not created',
        () async {
          final fresh = fileSystemBackendWithSeams('/nothing', os: disk);
          expect(await fresh.capabilities.otherWriters!.commitToken(), 0);
          await fresh.capabilities.otherWriters!.settle();
          expect(await disk.folderExists('/nothing'), isFalse);
          await fresh.dispose();
        },
      );

      test('the clock of a bucket without file locks still counts', () async {
        final bare = VolatileFileSystem()..lockSupported = false;
        final one = fileSystemBackendWithSeams('/store', os: bare);
        final two = fileSystemBackendWithSeams('/store', os: bare);
        final before = await one.capabilities.otherWriters!.commitToken();
        await one.write('k', _bytes(1));
        expect(await one.capabilities.otherWriters!.commitToken(), before);
        await two.write('j', _bytes(1));
        expect(
          await one.capabilities.otherWriters!.commitToken(),
          isNot(before),
        );
        await one.dispose();
        await two.dispose();
      });
    });
  });
}
