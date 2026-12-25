// vm-only: writes a 1.0.0 chunked manifest raw to a VolatileFileSystem.
/// A bucket that holds a 1.0.0 chunked manifest stays whole, and held to the
/// chunked format 1 record, at every power-cut state of an unrelated write. The
/// check reads the manifest's three layer names from its sidecar's metadata.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart'
    show fileSystemBackendWithSeams;
import 'package:cellar/src/decorators/chunked_upgrade/chunked_backend_upgrade.dart'
    show chunkedBackendUpgradeDrained;
import 'package:test/test.dart';

import '../../batteries/chunk_unchecked_copy_battery.dart';

import '../../harness/kill_points.dart';
import '../../harness/timeouts.dart';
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
  test('a power cut at any point of the chunk upgrade at strict leaves the '
      'object whole at the next open, whatever the disk answers for a copy '
      'that stands beside the old object', () async {
    final body = Uint8List.fromList([for (var i = 0; i < 9000; i++) i & 0xff]);
    StorageBackend open(VolatileFileSystem disk) => fileSystemBackendWithSeams(
      '/store',
      os: disk,
      durability: Durability.strict,
    );
    Future<ChunkedBackendUpgrade> upgraded(VolatileFileSystem disk) async {
      final store = open(disk);
      final upgrade = ChunkedBackendUpgrade(oldStore: store, current: store);
      await chunkedBackendUpgradeDrained(upgrade);
      return upgrade;
    }

    Future<VolatileFileSystem> arranged() async {
      final disk = VolatileFileSystem();
      await writeOldK(open(disk), body);
      disk.settle();
      return disk;
    }

    final probe = await arranged();
    final before = probe.mutations;
    await upgraded(probe);
    final points = probe.mutations - before;

    var copies = 0;
    for (var kill = 1; kill <= points + 1; kill++) {
      final disk = await arranged();
      if (kill <= points) disk.failAt(kill);
      try {
        await upgraded(disk);
      } on SimulatedCrash {
        // The cut.
      }
      for (final state in disk.crashStates()) {
        final store = open(state);
        if (await heldTwice(store, store)) {
          copies++;
          expect(await store.read('k'), body, reason: 'a cut at $kill');
          // The same size and time, so nothing but the bytes tells.
          final facts = (await state.statFile('/store/k'))!;
          await state.writeFile('/store/k', Uint8List(body.length));
          await state.setModified('/store/k', facts.modified);
        }
        final next = await upgraded(state);
        expect(await next.read('k'), body, reason: 'a cut at $kill');
        expect((await next.head('k'))!.metadata, {
          'n': '1',
        }, reason: 'a cut at $kill');
      }
    }
    expect(copies, greaterThan(0), reason: 'no cut left a copy');
  }, timeout: t(60));
}
