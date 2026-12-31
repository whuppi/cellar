/// A body that goes to the disk in slices: what an error, a crash and a dispose
/// between two slices leave, and how a name with a marker is judged.
library;

import 'dart:async';
import 'dart:io' show FileSystemException, OSError;
import 'dart:math';
import 'dart:typed_data';

import 'package:cellar/backend.dart' show StorageFullError;
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/spec_checked_os.dart';
import 'package:cellar/src/backends/file_system/store/object_pairs.dart';
import 'package:cellar/src/format/name_check.dart';
import 'package:cellar/src/format/specs.dart' show formatSpecs;
import 'package:test/test.dart';

import '../../harness/bytes_by.dart';
import '../../harness/hold.dart';
import '../../harness/timeouts.dart';
import '../../harness/volatile_file_system.dart';

/// Three slices of 256 KiB and a rest.
const int _length = 800 * 1024;

Uint8List _body(int seed, [int length = _length]) =>
    bytesBy(length, (i) => i * 7 + seed);

const _full = FileSystemException(
  'the disk is full',
  '/bucket/a',
  OSError('No space left on device', 28),
);

/// A disk whose slices are counted, and one of which can fail or be held.
final class _SliceDisk extends VolatileFileSystem {
  int slices = 0;
  int? failsAt;
  int? heldAt;
  final Hold hold = Hold();

  @override
  Future<FileWriter> openWrite(String path) async =>
      _SliceWriter(this, await super.openWrite(path));

  /// Every file in the bucket's folder.
  Future<List<String>> files() async => [
    await for (final entry in listFolder('/bucket', recursive: false))
      if (entry.isFile) entry.path.split('/').last,
  ]..sort();
}

final class _SliceWriter implements FileWriter {
  _SliceWriter(this._disk, this._inner);

  final _SliceDisk _disk;
  final FileWriter _inner;

  @override
  Future<void> add(List<int> bytes) async {
    final slice = ++_disk.slices;
    if (slice == _disk.heldAt) await _disk.hold.arrive();
    if (slice == _disk.failsAt) throw _full;
    await _inner.add(bytes);
  }

  @override
  Future<void> close() => _inner.close();
}

FileSystemBackend _on(VolatileFileSystem disk, {String? ownerId}) =>
    fileSystemBackendWithSeams(
      '/bucket',
      os: disk,
      checksum: true,
      verifyReads: true,
      ownerId: ownerId,
      disposeWait: Duration.zero,
    );

Future<void> _write(
  FileSystemBackend backend,
  int seed,
  bool stream, [
  int length = _length,
]) => stream
    ? backend.writeStream('a', Stream.value(_body(seed, length)))
    : backend.write('a', _body(seed, length));

/// Registers the checks over a disk in memory.
void registerFileSystemSlicesTests() {
  for (final stream in [false, true]) {
    final call = stream ? 'writeStream' : 'write';

    group('a body in slices, $call', () {
      test('goes to the disk as four slices and reads back', () async {
        final disk = _SliceDisk();
        final backend = _on(disk);
        addTearDown(backend.dispose);
        await _write(backend, 1, stream);
        expect(disk.slices, 4);
        expect(await backend.read('a'), _body(1));
      }, timeout: t(10));

      test('an error of any slice fails the call and leaves the old object '
          'and no temp', () async {
        for (var slice = 1; slice <= 4; slice++) {
          final disk = _SliceDisk();
          final backend = _on(disk);
          addTearDown(backend.dispose);
          await _write(backend, 1, stream);
          final before = await disk.files();
          disk
            ..slices = 0
            ..failsAt = slice;
          await expectLater(
            _write(backend, 2, stream),
            throwsA(isA<StorageFullError>()),
            reason: 'slice $slice',
          );
          expect(
            disk.slices,
            slice,
            reason: 'no slice follows the one that failed',
          );
          expect(await backend.read('a'), _body(1));
          expect(await disk.files(), before);
        }
      }, timeout: t(10));

      test('a dispose that no longer waits stops the call before its next '
          'slice, and the old object stays', () async {
        final disk = _SliceDisk();
        final backend = _on(disk);
        await _write(backend, 1, stream);
        final before = await disk.files();
        disk
          ..slices = 0
          ..heldAt = 2;
        final writing = _write(backend, 2, stream);
        final ended = expectLater(writing, throwsA(isA<StateError>()));
        await disk.hold.reached;
        await backend.dispose();
        disk.hold.release();
        await ended;
        expect(disk.slices, 2);
        final next = _on(disk);
        addTearDown(next.dispose);
        expect(await next.read('a'), _body(1));
        expect(await disk.files(), before);
      }, timeout: t(10));

      test('a crash at any step leaves the old object or the new one, '
          'whole', () async {
        // Two slices: a crash builds many disks, each with its own copy.
        const length = 257 * 1024;
        final bodies = [_body(1, length), _body(2, length)];
        var crashes = 0;
        for (var step = 1; ; step++) {
          final disk = _SliceDisk();
          final backend = _on(disk);
          await _write(backend, 1, stream, length);
          disk.failAt(step);
          var crashed = false;
          try {
            await _write(backend, 2, stream, length);
          } on Object {
            crashed = true;
          }
          if (!crashed) break;
          crashes++;
          for (final state in disk.crashStates()) {
            final read = await _on(state, ownerId: 'f' * 16).read('a');
            expect(
              bodies.any((body) => ObjectPairs.sameBytes(body, read)),
              isTrue,
              reason: 'a crash at step $step',
            );
          }
        }
        expect(crashes, greaterThan(5));
      }, timeout: t(60));
    });
  }

  group('a name with a marker', () {
    test('is judged as the rules of the first format judge it', () {
      final os = SpecCheckedFileSystemOs(VolatileFileSystem(), base: '/bucket');
      final oldest = formatSpecs['file_system']!.first;
      final random = Random(5);
      const pieces = [
        '.cellar_write.',
        '.cellar_tombstone.',
        '0123456789abc',
        'a',
        '.meta.json',
        '/',
        '.',
        'b/c',
      ];
      var temps = 0;
      var tombstones = 0;
      for (var i = 0; i < 20000; i++) {
        final name = [
          'x',
          for (var n = random.nextInt(4); n >= 0; n--)
            pieces[random.nextInt(pieces.length)],
        ].join();
        final rule = ruleFor(oldest, name)?.id;
        expect(os.isOlderWriteTemp('/bucket/$name'), rule == 'writeTemp');
        expect(os.isTombstone('/bucket/$name'), rule == 'tombstone');
        if (rule == 'writeTemp') temps++;
        if (rule == 'tombstone') tombstones++;
      }
      expect(temps, greaterThan(100));
      expect(tombstones, greaterThan(100));
    }, timeout: t(10));
  });
}
