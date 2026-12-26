/// Two backends on one disk, as a second isolate or a second process of an
/// app is: a commit of one is never interleaved with a commit of the other.
/// Each scenario holds one instance in the middle of its commit and asks the
/// other for a change of the same key.
library;

import 'dart:typed_data';

import 'package:cellar/backend.dart'
    show WriteBusyError, WriteError, WriteOptions;
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:cellar/src/foundation/event_loop/event_loop.dart';
import 'package:cellar/src/foundation/key_hash.dart';
import 'package:test/test.dart';

import '../../harness/holding_disk.dart';
import '../../harness/real_time.dart';
import '../../harness/step_log.dart';
import '../../harness/volatile_file_system.dart';

const _bound = Duration(seconds: 10);

bool _bodyTempRename(String from, String to) =>
    from.contains(FileSystemBackend.writeTempSuffix) &&
    !to.endsWith('.meta.json');

bool _sidecarRename(String from, String to) => to.endsWith('.meta.json');

Uint8List _bytes(int length, int value) =>
    Uint8List.fromList(List.filled(length, value));

WriteOptions _by(String writer) =>
    WriteOptions(contentType: 'type/$writer', metadata: {'writer': writer});

Future<void> _expectObject(
  FileSystemBackend backend,
  String key,
  Uint8List bytes,
  String writer,
) async {
  final info = (await backend.head(key))!;
  expect(info.size, bytes.length, reason: 'head names the size of the bytes');
  expect(info.contentType, 'type/$writer');
  expect(info.metadata, {'writer': writer});
  expect(await backend.read(key), bytes);
}

void registerFileSystemTwoInstancesTests() {
  group('two instances on one disk', () {
    late HoldingDisk disk;
    late FileSystemBackend a;
    late FileSystemBackend b;

    setUp(() {
      disk = HoldingDisk();
      a = fileSystemBackendWithSeams('/store', os: disk);
      b = fileSystemBackendWithSeams('/store', os: disk);
    });

    group('two instances on one disk', () {
      test('two writes of one key with different metadata commit one after the '
          'other, each whole', () async {
        final held = disk.holdNextRename(_bodyTempRename);
        final writeA = a.write('k', _bytes(40, 1), _by('a'));
        await held.reached.boundedStep(
          _bound,
          'the held call reaches its hold',
        );
        var bDone = false;
        final writeB = b
            .write('k', _bytes(70, 2), _by('b'))
            .then((_) => bDone = true);
        await eventLoopTurn();
        expect(bDone, isFalse, reason: 'B waits for the stripe A holds');
        held.release();
        await Future.wait([writeA, writeB])
            .boundedStep(_bound, 'every concurrent call finishes');

        await _expectObject(a, 'k', _bytes(70, 2), 'b');
        await _expectObject(b, 'k', _bytes(70, 2), 'b');
      });

      test('a prefix delete of the other instance, asked for between the '
          'sidecar and the rename of a commit, waits for it', () async {
        final held = disk.holdNextRename(_bodyTempRename);
        final write = a.write('k', _bytes(40, 1), _by('a'));
        await held.reached.boundedStep(
          _bound,
          'the held call reaches its hold',
        );
        var deleted = false;
        final delete = b.deletePrefix('k').then((_) => deleted = true);
        await eventLoopTurn();
        expect(deleted, isFalse, reason: 'the delete waits for the commit');
        held.release();
        await Future.wait([write, delete])
            .boundedStep(_bound, 'every concurrent call finishes');

        expect(await a.exists('k'), isFalse);
        expect(await disk.fileExists('/store/k.meta.json'), isFalse);
      });

      for (final (prefix, lands) in [('p/', false), ('p/k', true)]) {
        test('a buffered write whose body fills while the other instance '
            'deletes the prefix $prefix, which '
            '${lands ? 'does not cover its folder, commits after it' : 'covers its folder, fails with a WriteError and stores nothing'}, '
            'and the next write is whole', () async {
          await a.write('p/other', _bytes(10, 3), _by('a'));
          final held = disk.holdNextWrite(
            (path) => path.contains(FileSystemBackend.writeTempSuffix),
          );
          final write = a.write('p/k', _bytes(40, 1), _by('a'));
          final ended = write.then<Object?>(
            (_) => null,
            onError: (Object error) => error,
          );
          await held.reached.boundedStep(
            _bound,
            'the held call reaches its hold',
          );
          await b
              .deletePrefix(prefix)
              .boundedStep(_bound, 'the prefix delete finishes');
          held.release();
          final error = await ended.boundedStep(_bound, 'the write ends');
          expect(error, lands ? isNull : isA<WriteError>());
          expect(await a.exists('p/k'), lands);
          expect(await disk.fileExists('/store/p/k.meta.json'), lands);

          await a.write('p/k', _bytes(40, 1), _by('a'));
          await _expectObject(b, 'p/k', _bytes(40, 1), 'a');
        });
      }

      test('a write of the source asked for by the other instance while a move '
          'waits to rename commits after the move', () async {
        await a.write('a', _bytes(40, 1), _by('a'));
        final held = disk.holdNextRename((from, to) => from == '/store/a');
        final move = a.capabilities.mover!.move('a', 'b');
        await held.reached.boundedStep(
          _bound,
          'the held call reaches its hold',
        );
        var written = false;
        final write = b
            .write('a', _bytes(70, 2), _by('b'))
            .then((_) => written = true);
        await eventLoopTurn();
        expect(written, isFalse, reason: 'the move holds its source');
        held.release();
        await Future.wait([move, write])
            .boundedStep(_bound, 'every concurrent call finishes');

        await _expectObject(a, 'b', _bytes(40, 1), 'a');
        await _expectObject(a, 'a', _bytes(70, 2), 'b');
      });

      test('a write asked for by the other instance while a metadata change '
          'waits to rename commits after it, whole', () async {
        await a.write('k', _bytes(40, 1), _by('a'));
        final held = disk.holdNextRename(_sidecarRename);
        final change = a.replaceMetadata(
          'k',
          contentType: 'type/c',
          metadata: const {'writer': 'c'},
        );
        await held.reached.boundedStep(
          _bound,
          'the held call reaches its hold',
        );
        var written = false;
        final write = b
            .write('k', _bytes(70, 2), _by('b'))
            .then((_) => written = true);
        await eventLoopTurn();
        expect(written, isFalse, reason: 'the change holds the key');
        held.release();
        await Future.wait([change, write])
            .boundedStep(_bound, 'every concurrent call finishes');

        await _expectObject(a, 'k', _bytes(70, 2), 'b');
      });

      test('a metadata change of the other instance, asked for while a write '
          'waits to rename, applies to the body that write leaves', () async {
        await a.write('k', _bytes(40, 1), _by('a'));
        final held = disk.holdNextRename(_bodyTempRename);
        final write = a.write('k', _bytes(70, 2), _by('b'));
        await held.reached.boundedStep(
          _bound,
          'the held call reaches its hold',
        );
        var changed = false;
        final change = b
            .replaceMetadata(
              'k',
              contentType: 'type/c',
              metadata: const {'writer': 'c'},
            )
            .then((_) => changed = true);
        await eventLoopTurn();
        expect(changed, isFalse, reason: 'the change waits for the commit');
        held.release();
        await Future.wait([write, change])
            .boundedStep(_bound, 'every concurrent call finishes');

        await _expectObject(a, 'k', _bytes(70, 2), 'c');
      });

      test('a commit on another stripe does not wait', () async {
        final held = disk.holdNextRename(_bodyTempRename);
        final writeA = a.write('k0', _bytes(40, 1), _by('a'));
        await held.reached.boundedStep(
          _bound,
          'the held call reaches its hold',
        );
        // Of the keys tried, the first whose stripe is not k0's goes through.
        var other = 'k1';
        for (var i = 1; i < 64; i++) {
          other = 'other$i';
          if (!_sameStripe('k0', other)) break;
        }
        await b
            .write(other, _bytes(10, 3), _by('b'))
            .boundedStep(_bound, 'the write finishes');
        held.release();
        await writeA.boundedStep(_bound, 'the write finishes');
        await _expectObject(a, other, _bytes(10, 3), 'b');
      });

      test('a kill of the instance that holds a stripe releases it, and the '
          'other instance goes on', () async {
        final held = disk.holdNextRename(_bodyTempRename);
        final writeA = a.write('k', _bytes(40, 1), _by('a'));
        await held.reached.boundedStep(
          _bound,
          'the held call reaches its hold',
        );
        expect(disk.locksHeld, greaterThan(0));

        final left = disk.afterKill();
        expect(left.locksHeld, 0, reason: 'every lock dies with its process');
        final survivor = fileSystemBackendWithSeams('/store', os: left);
        await survivor
            .write('k', _bytes(70, 2), _by('b'))
            .boundedStep(_bound, 'the surviving write finishes');
        await _expectObject(survivor, 'k', _bytes(70, 2), 'b');

        held.release();
        await writeA.boundedStep(_bound, 'the write finishes');
      });

      test('a stripe held for longer than the wait fails the commit with a '
          'WriteBusyError and leaves the key as it was', () async {
        final impatient = fileSystemBackendWithSeams(
          '/store',
          os: disk,
          lockWait: const Duration(milliseconds: 200),
        );
        final held = disk.holdNextRename(_bodyTempRename);
        final writeA = a.write('k', _bytes(40, 1), _by('a'));
        await held.reached.boundedStep(
          _bound,
          'the held call reaches its hold',
        );

        await expectLater(
          impatient
              .write('k', _bytes(70, 2), _by('b'))
              .boundedStep(_bound, 'the impatient write finishes'),
          throwsA(isA<WriteBusyError>().having((e) => e.key, 'key', 'k')),
        );
        held.release();
        await writeA.boundedStep(_bound, 'the write finishes');

        await _expectObject(a, 'k', _bytes(40, 1), 'a');
        final leftovers = [
          await for (final entry in disk.listFolder('/store', recursive: true))
            if (entry.path.contains(FileSystemBackend.writeTempSuffix))
              entry.path,
        ];
        expect(leftovers, isEmpty, reason: 'the failed write removed its temp');
      });

      for (final (what, lock, busy) in [
        ('the volume lock', 'locks/10', true),
        ('the counter\'s lock, which no writer at work keeps', 'clock', false),
      ]) {
        test(
          '$what held for longer than the wait fails a change of a volume '
          'with ${busy ? 'a WriteBusyError' : 'a plain WriteError'}',
          () async {
            await a.write('k', _bytes(4, 1));
            final impatient = fileSystemBackendWithSeams(
              '/store',
              os: disk,
              lockWait: const Duration(milliseconds: 200),
            );
            final held = await disk.lockFile('/store/.cellar/$lock');
            await expectLater(
              impatient.capabilities.volumes!
                  .create('v')
                  .boundedStep(_bound, 'the impatient create finishes'),
              throwsA(
                isA<WriteError>().having(
                  (e) => e is WriteBusyError,
                  'is a WriteBusyError',
                  busy,
                ),
              ),
            );
            if (!busy) {
              await expectLater(
                impatient.write('k', _bytes(5, 2)),
                throwsA(isNot(isA<WriteBusyError>())),
              );
            }
            await held.release();
            expect(await a.read('k'), _bytes(4, 1));
          },
        );
      }

      test(
        'a wait that ends in time delays a commit and does not fail it',
        () async {
          final patient = fileSystemBackendWithSeams(
            '/store',
            os: disk,
            lockWait: const Duration(seconds: 5),
          );
          final held = disk.holdNextRename(_bodyTempRename);
          final writeA = a.write('k', _bytes(40, 1), _by('a'));
          await held.reached.boundedStep(
            _bound,
            'the held call reaches its hold',
          );
          final writeB = patient.write('k', _bytes(70, 2), _by('b'));
          await givenTime(
            const Duration(milliseconds: 300),
            stays: 'the patient lock waits while the commit is held',
          );
          held.release();
          await Future.wait([writeA, writeB])
              .boundedStep(_bound, 'every concurrent call finishes');
          await _expectObject(a, 'k', _bytes(70, 2), 'b');
        },
      );
    });

    group('a disk without file locks', () {
      test('commits go on and the notice arrives once', () async {
        final bare = VolatileFileSystem()..lockSupported = false;
        final notices = <String>[];
        final backend = fileSystemBackendWithSeams(
          '/store',
          os: bare,
          onNotice: (notice) => notices.add(notice.message),
        );
        await backend.write('k', _bytes(10, 1), _by('a'));
        await backend.write('k', _bytes(20, 2), _by('b'));
        await backend.replaceMetadata(
          'k',
          contentType: 'type/c',
          metadata: const {'writer': 'c'},
        );
        await backend.delete('k');
        await backend.deletePrefix('');

        expect(notices, hasLength(1));
        expect(notices.single, contains('no file locks'));
        expect(bare.locksHeld, 0);
      });

      test(
        'the commit counter counts every commit of one instance, one commit at '
        'a time, without file locks',
        () async {
          final bare = VolatileFileSystem(now: () => DateTime.utc(2026, 1, 1))
            ..lockSupported = false;
          final backend = fileSystemBackendWithSeams('/store', os: bare);
          await Future.wait([
            for (var i = 0; i < 20; i++) backend.write('k$i', _bytes(10, i)),
          ]);
          expect(await fileSystemBackendReadClock(backend), 20);
        },
      );
    });
  });
}

bool _sameStripe(String x, String y) => _stripe(x) == _stripe(y);

int _stripe(String key) => keyHash(key) & 15;
