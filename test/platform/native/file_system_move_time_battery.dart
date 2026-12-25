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
VolatileFileSystem _disk() => VolatileFileSystem(now: () => DateTime.utc(2026));

void registerFileSystemMoveTimeTests() {
  test(
    'a move that fails after its time step leaves the source its etag',
    () async {
      final probe = _disk();
      final probed = fileSystemBackendWithSeams(_root, os: probe);
      await probed.write('b', _bytes('same'));
      await probed.write('a', _bytes('same'));
      final start = probe.mutations;
      await probed.move('a', 'b');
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
          await backend.move('a', 'b');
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
}
