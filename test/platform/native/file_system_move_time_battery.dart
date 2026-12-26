/// A move whose body must be given a new time to tell it apart from the object
/// it replaces, and which then fails, leaves the source with the etag it had.
library;

import 'dart:io' show FileSystemException;
import 'dart:typed_data';
import 'dart:convert';

import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:test/test.dart';

import '../../harness/volatile_file_system.dart';

const _root = '/store';

Uint8List _bytes(String text) => Uint8List.fromList(utf8.encode(text));

/// A disk whose clock stands still, so two bodies written alike tie in time.
VolatileFileSystem _disk({DateTime Function()? now}) =>
    VolatileFileSystem(now: now ?? () => DateTime.utc(2026));

/// A time that is not a whole millisecond: what the Mac keeps.
DateTime _microsecondTime() =>
    DateTime.utc(2026).add(const Duration(microseconds: 123457));

void registerFileSystemMoveTimeTests() {
  test(
    'a move that fails after its time step leaves the source its etag',
    () async {
      final probe = _disk();
      final probed = fileSystemBackendWithSeams(_root, os: probe);
      await probed.write('b', _bytes('same'));
      await probed.write('a', _bytes('same'));
      final start = probe.mutations;
      await probed.capabilities.mover!.move('a', 'b');
      final points = probe.mutations - start;
      expect(points, greaterThan(0), reason: 'the move performed no mutation');

      for (var point = 1; point <= points; point++) {
        final disk = _disk();
        final backend = fileSystemBackendWithSeams(_root, os: disk);
        await backend.write('b', _bytes('same'));
        await backend.write('a', _bytes('same'));
        final etag = (await backend.head('a'))!.etag;

        disk.throwAt(point, FileSystemException('injected failure', _root));
        try {
          await backend.capabilities.mover!.move('a', 'b');
        } catch (_) {
          // A failed move is the point of this loop: its outcome is checked below.
        }

        final fresh = fileSystemBackendWithSeams(_root, os: disk);
        final source = await fresh.head('a');
        if (source == null) continue;
        expect(
          source.etag,
          etag,
          reason:
              'the failed move at mutation $point of $points changed the '
              'source\'s etag',
        );
      }
    },
  );

  test('the same cut points, on a clock that is not a whole millisecond: the '
      'source keeps its etag at each point', () async {
    final probe = _disk(now: _microsecondTime);
    final probed = fileSystemBackendWithSeams(_root, os: probe);
    await probed.write('b', _bytes('same'));
    await probed.write('a', _bytes('same'));
    final start = probe.mutations;
    await probed.capabilities.mover!.move('a', 'b');
    final points = probe.mutations - start;
    expect(points, 12, reason: 'the move has a different number of mutations');

    final changed = <String>[];
    for (var point = 1; point <= points; point++) {
      final disk = _disk(now: _microsecondTime);
      final backend = fileSystemBackendWithSeams(_root, os: disk);
      await backend.write('b', _bytes('same'));
      await backend.write('a', _bytes('same'));
      final etag = (await backend.head('a'))!.etag;

      disk.throwAt(point, FileSystemException('injected failure', _root));
      try {
        await backend.capabilities.mover!.move('a', 'b');
      } catch (_) {
        // A failed move is the point of this loop.
      }
      final fresh = fileSystemBackendWithSeams(_root, os: disk);
      final source = await fresh.head('a');
      if (source != null && source.etag != etag) {
        changed.add('point $point of $points: $etag -> ${source.etag}');
      }
    }
    expect(
      changed,
      isEmpty,
      reason: 'the failed move changed the source\'s etag',
    );
  });
}
