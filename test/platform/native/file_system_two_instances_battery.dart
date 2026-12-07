/// Two backends on one disk, as a second isolate or a second process of an
/// app is: a commit of one is never interleaved with a commit of the other.
/// Each scenario holds one instance in the middle of its commit and asks the
/// other for a change of the same key.
library;

import 'dart:typed_data';

import 'package:cellar/cellar_lowlevel.dart' show WriteError, WriteOptions;
import 'package:cellar/src/backends/file_system/file_system_backend_native.dart';
import 'package:cellar/src/core/key_hash.dart';
import 'package:test/test.dart';

import '../../harness/holding_disk.dart';
import '../../harness/volatile_file_system.dart';

const _bound = Duration(seconds: 10);

/// Long enough for a waiting instance to show that it has not gone on.
const _settle = Duration(milliseconds: 150);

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
      a = FileSystemBackend('/store', os: disk);
      b = FileSystemBackend('/store', os: disk);
    });

    group('two instances on one disk', () {
      test('two writes of one key with different metadata commit one after the '
          'other, each whole', () async {
        final held = disk.holdNextRename(_bodyTempRename);
        final writeA = a.write('k', _bytes(40, 1), _by('a'));
        await held.reached.timeout(_bound);
        var bDone = false;
        final writeB = b
            .write('k', _bytes(70, 2), _by('b'))
            .then((_) => bDone = true);
        await Future<void>.delayed(_settle);
        expect(bDone, isFalse, reason: 'B waits for the stripe A holds');
        held.release();
        await Future.wait([writeA, writeB]).timeout(_bound);

        await _expectObject(a, 'k', _bytes(70, 2), 'b');
        await _expectObject(b, 'k', _bytes(70, 2), 'b');
      });

      test('a prefix delete of the other instance, asked for between the '
          'sidecar and the rename of a commit, waits for it', () async {
        final held = disk.holdNextRename(_bodyTempRename);
        final write = a.write('k', _bytes(40, 1), _by('a'));
        await held.reached.timeout(_bound);
        var deleted = false;
        final delete = b.deletePrefix('k').then((_) => deleted = true);
        await Future<void>.delayed(_settle);
        expect(deleted, isFalse, reason: 'the delete waits for the commit');
        held.release();
        await Future.wait([write, delete]).timeout(_bound);

        expect(await a.exists('k'), isFalse);
        expect(await disk.fileExists('/store/k.meta.json'), isFalse);
      });

      test('a write of the source asked for by the other instance while a move '
          'waits to rename commits after the move', () async {
        await a.write('a', _bytes(40, 1), _by('a'));
        final held = disk.holdNextRename((from, to) => from == '/store/a');
        final move = a.move('a', 'b');
        await held.reached.timeout(_bound);
        var written = false;
        final write = b
            .write('a', _bytes(70, 2), _by('b'))
            .then((_) => written = true);
        await Future<void>.delayed(_settle);
        expect(written, isFalse, reason: 'the move holds its source');
        held.release();
        await Future.wait([move, write]).timeout(_bound);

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
        await held.reached.timeout(_bound);
        var written = false;
        final write = b
            .write('k', _bytes(70, 2), _by('b'))
            .then((_) => written = true);
        await Future<void>.delayed(_settle);
        expect(written, isFalse, reason: 'the change holds the key');
        held.release();
        await Future.wait([change, write]).timeout(_bound);

        await _expectObject(a, 'k', _bytes(70, 2), 'b');
      });

      test('a metadata change of the other instance, asked for while a write '
          'waits to rename, applies to the body that write leaves', () async {
        await a.write('k', _bytes(40, 1), _by('a'));
        final held = disk.holdNextRename(_bodyTempRename);
        final write = a.write('k', _bytes(70, 2), _by('b'));
        await held.reached.timeout(_bound);
        var changed = false;
        final change = b
            .replaceMetadata(
              'k',
              contentType: 'type/c',
              metadata: const {'writer': 'c'},
            )
            .then((_) => changed = true);
        await Future<void>.delayed(_settle);
        expect(changed, isFalse, reason: 'the change waits for the commit');
        held.release();
        await Future.wait([write, change]).timeout(_bound);

        await _expectObject(a, 'k', _bytes(70, 2), 'c');
      });

      test('a commit on another stripe does not wait', () async {
        final held = disk.holdNextRename(_bodyTempRename);
        final writeA = a.write('k0', _bytes(40, 1), _by('a'));
        await held.reached.timeout(_bound);
        // Of the keys tried, the first whose stripe is not k0's goes through.
        var other = 'k1';
        for (var i = 1; i < 64; i++) {
          other = 'other$i';
          if (!_sameStripe('k0', other)) break;
        }
        await b.write(other, _bytes(10, 3), _by('b')).timeout(_bound);
        held.release();
        await writeA.timeout(_bound);
        await _expectObject(a, other, _bytes(10, 3), 'b');
      });

      test('a kill of the instance that holds a stripe releases it, and the '
          'other instance goes on', () async {
        final held = disk.holdNextRename(_bodyTempRename);
        final writeA = a.write('k', _bytes(40, 1), _by('a'));
        await held.reached.timeout(_bound);
        expect(disk.locksHeld, greaterThan(0));

        final left = disk.afterKill();
        expect(left.locksHeld, 0, reason: 'every lock dies with its process');
        final survivor = FileSystemBackend('/store', os: left);
        await survivor.write('k', _bytes(70, 2), _by('b')).timeout(_bound);
        await _expectObject(survivor, 'k', _bytes(70, 2), 'b');

        held.release();
        await writeA.timeout(_bound);
      });

      test('a stripe held for longer than the wait fails the commit with a '
          'WriteError and leaves the key as it was', () async {
        final impatient = FileSystemBackend(
          '/store',
          os: disk,
          lockWait: const Duration(milliseconds: 200),
        );
        final held = disk.holdNextRename(_bodyTempRename);
        final writeA = a.write('k', _bytes(40, 1), _by('a'));
        await held.reached.timeout(_bound);

        await expectLater(
          impatient.write('k', _bytes(70, 2), _by('b')).timeout(_bound),
          throwsA(isA<WriteError>()),
        );
        held.release();
        await writeA.timeout(_bound);

        await _expectObject(a, 'k', _bytes(40, 1), 'a');
        final leftovers = [
          await for (final entry in disk.listFolder('/store', recursive: true))
            if (entry.path.contains(FileSystemBackend.writeTempSuffix))
              entry.path,
        ];
        expect(leftovers, isEmpty, reason: 'the failed write removed its temp');
      });

      test(
        'a wait that ends in time delays a commit and does not fail it',
        () async {
          final patient = FileSystemBackend(
            '/store',
            os: disk,
            lockWait: const Duration(seconds: 5),
          );
          final held = disk.holdNextRename(_bodyTempRename);
          final writeA = a.write('k', _bytes(40, 1), _by('a'));
          await held.reached.timeout(_bound);
          final writeB = patient.write('k', _bytes(70, 2), _by('b'));
          await Future<void>.delayed(const Duration(milliseconds: 300));
          held.release();
          await Future.wait([writeA, writeB]).timeout(_bound);
          await _expectObject(a, 'k', _bytes(70, 2), 'b');
        },
      );
    });

    group('a disk without file locks', () {
      test('commits go on and the notice arrives once', () async {
        final bare = VolatileFileSystem()..lockSupported = false;
        final notices = <String>[];
        final backend = FileSystemBackend(
          '/store',
          os: bare,
          onNotice: notices.add,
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
        'the clock still runs in one instance, one commit at a time',
        () async {
          final bare = VolatileFileSystem(now: () => DateTime.utc(2026, 1, 1))
            ..lockSupported = false;
          final backend = FileSystemBackend('/store', os: bare);
          await Future.wait([
            for (var i = 0; i < 20; i++) backend.write('k$i', _bytes(10, i)),
          ]);
          final times = {
            for (final info in await backend.list(''))
              info.lastModified.microsecondsSinceEpoch,
          };
          expect(times, hasLength(20), reason: 'no two commits share a time');
          expect((await backend.readClock()).commits, 20);
        },
      );
    });
  });
}

bool _sameStripe(String x, String y) => _stripe(x) == _stripe(y);

int _stripe(String key) => keyHash(key) & 15;
