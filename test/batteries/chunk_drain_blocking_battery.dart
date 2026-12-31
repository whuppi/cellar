/// How long the drain of 1.0.0's chunked objects holds the isolate, and a listing
/// after it: the first open after the upgrade moves every object that a user has.
library;

import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/src/decorators/chunked_upgrade/chunked_backend_upgrade.dart';
import 'package:test/test.dart';

import '../harness/bytes_by.dart';
import '../harness/in_memory_backend.dart';
import '../harness/test_scoped_store.dart' show endsWithTest;
import '../harness/timeouts.dart';
import '../harness/turning_part_store.dart';
import 'blocking_battery.dart' show blockingTag, holdBytesLaw, holdObjectsLaw;

const int _largeChunk = 16 * 1024 * 1024;

const String _law =
    'the drain of 1.0.0 chunks holds the isolate no longer for more data';

/// The drain over stores in memory. They answer at once, so nothing but the
/// drain itself lets the event loop turn. Over a folder or a database every call
/// waits for the system, and many small objects would show its gaps alone.
void runChunkDrainInMemoryBattery() {
  group('$_law, over InMemoryBackend', () {
    late StorageBackend store;

    test(
      'many small objects',
      () async {
        await holdObjectsLaw(
          'InMemoryBackend, drain of',
          (count) async =>
              () => _drained(store, store),
          stores: (512, 4096),
          // The store in memory keeps its objects in maps, which grow in one step
          // and longer for more of them. asks_battery.dart holds the drain's own
          // pauses.
          judged: false,
          before: (count) async {
            store = endsWithTest(InMemoryBackend());
            await _plantMany(store, count);
          },
        );
        expect((await store.head('k000000'))!.size, 8);
        expect(await store.exists('k000000__manifest'), isFalse);
      },
      tags: blockingTag,
      timeout: t(60),
    );

    test(
      'a page of a listing over many small objects',
      () async {
        await holdObjectsLaw('InMemoryBackend over 1.0.0 chunks, listPage of', (
          count,
        ) async {
          final store = endsWithTest(InMemoryBackend());
          await _plantMany(store, count);
          final upgrade = ChunkedBackendUpgrade(
            oldStore: store,
            current: store,
          );
          addTearDown(upgrade.dispose);
          await chunkedBackendUpgradeDrained(upgrade);
          return () async {
            final page = await upgrade.listPage('', limit: 4);
            expect(page.entries, hasLength(4));
          };
        }, stores: (512, 6144));
      },
      tags: blockingTag,
      timeout: t(60),
    );
  });
  runLargeChunkDrainBattery(
    'PartStoreBackend',
    () async => _parts(1024 * 1024),
    createOld: () async => _parts(_largeChunk, handsOver: true),
  );
}

/// The drain of one object in one large chunk, whose size the application chose,
/// over the empty stores that [create] makes. The old store is the same one
/// unless [createOld] makes another. [platformStep] is what the platform of the
/// store does in one step.
void runLargeChunkDrainBattery(
  String label,
  Future<StorageBackend> Function() create, {
  Future<StorageBackend> Function()? createOld,
  Future<void> Function()? platformStep,
}) {
  test(
    '$_law, over $label: one object in one large chunk',
    () async {
      late StorageBackend store;
      late StorageBackend old;
      await holdBytesLaw(
        '$label, drain of a chunk of',
        (size) async =>
            () => _drained(old, store),
        platformStep: platformStep,
        before: (size) async {
          store = await create();
          old = await createOld?.call() ?? store;
          await plantOldChunk(old, 'a', bytesBy(size, _byte));
        },
      );
      expect((await store.head('a'))!.size, _largeChunk);
      expect(await old.exists('a__manifest'), isFalse);
    },
    tags: blockingTag,
    timeout: t(60),
  );
}

Future<void> _drained(StorageBackend old, StorageBackend current) async {
  final upgrade = ChunkedBackendUpgrade(oldStore: old, current: current);
  await chunkedBackendUpgradeDrained(upgrade);
  await upgrade.dispose();
}

int _byte(int i) => i * 7 + 3;

/// With [handsOver], a copy that the store makes of a large chunk is not measured
/// as the drain's.
StorageBackend _parts(int partSize, {bool handsOver = false}) => endsWithTest(
  PartStoreBackend(
    store: TurningPartStore(maxValueBytes: partSize, handsOver: handsOver),
    partSize: partSize,
  ),
);

Future<void> _plantMany(StorageBackend store, int count) async {
  for (var i = 0; i < count; i++) {
    await plantOldChunk(store, 'k${'$i'.padLeft(6, '0')}', bytesBy(8, _byte));
  }
}

/// Writes [body] as 1.0.0 stored it under [key], in one chunk.
Future<void> plantOldChunk(
  StorageBackend store,
  String key,
  Uint8List body,
) async {
  const type = 'application/octet-stream';
  await store.write(
    '${key}__g0__c0',
    body,
    const WriteOptions(contentType: type),
  );
  await store.write(
    '${key}__manifest',
    Uint8List(0),
    WriteOptions(
      contentType: type,
      metadata: {
        'generation': '0',
        'chunkCount': '1',
        'totalSize': '${body.length}',
      },
    ),
  );
}
