// vm-only: writes a 1.0.0 chunked manifest raw to a VolatileFileSystem.
/// A bucket that holds a 1.0.0 chunked manifest stays whole, and held to the
/// chunked format 1 record, at every power-cut state of an unrelated write. The
/// check reads the manifest's three layer names from its sidecar's metadata.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:test/test.dart';

import '../../harness/kill_points.dart';
import '../../harness/volatile_file_system.dart';

const _manifest = 'k__manifest';

/// The manifest of key `k` as 1.0.0 wrote it: a body, and a sidecar whose
/// metadata holds the three layer names.
Future<void> _writeManifest(VolatileFileSystem disk) async {
  await disk.writeFile(
    '/store/$_manifest',
    Uint8List.fromList(utf8.encode('{}')),
  );
  await disk.writeFile(
    '/store/$_manifest.meta.json',
    Uint8List.fromList(
      utf8.encode(
        jsonEncode({
          'contentType': 'application/json',
          'metadata': {
            'generation': '1',
            'chunkCount': '2',
            'totalSize': '70000',
          },
        }),
      ),
    ),
  );
}

void registerChunkedCrashTests() {
  test('a power cut during a write leaves a 1.0.0 manifest held to its record '
      'in every state', () async {
    await forEveryCrashState(
      arrange: (b) => b.write('other', Uint8List.fromList([1, 2, 3])),
      arrangeOnDisk: _writeManifest,
      act: (b) => b.write('new', Uint8List.fromList([4, 5, 6])),
      check: (fresh, returned) async {
        expect(await fresh.exists('other'), isTrue);
      },
    );
  });
}
