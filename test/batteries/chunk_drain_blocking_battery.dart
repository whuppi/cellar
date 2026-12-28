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
import 'blocking_battery.dart' show holdBytesLaw, holdObjectsLaw;

/// The drain over stores in memory, which answer at once.
void runChunkDrainInMemoryBattery() => runChunkDrainBlockingBattery(
  'InMemoryBackend',
  () async => endsWithTest(InMemoryBackend()),
  createOldForChunk: () => _parts(_largeChunk),
  createForChunk: () => _parts(1024 * 1024),
);

/// Registers the drain under the law of the blocking battery, over the empty
/// stores that [create] makes. [stores] are the two numbers of small objects, and
/// [createOldForChunk] and [createForChunk] make the old and the current store of
/// the large chunk where they are two.
void runChunkDrainBlockingBattery(
  String label,
  Future<StorageBackend> Function() create, {
  (int, int) stores = (8, 2048),
  Future<StorageBackend> Function()? createOldForChunk,
  Future<StorageBackend> Function()? createForChunk,
}) {
  group('the drain of 1.0.0 chunks holds the isolate no longer for more data, '
      'over $label', () {
    late StorageBackend store;
    StorageBackend? oldStore;
    Future<void> drain() async {
      final upgrade = ChunkedBackendUpgrade(
        oldStore: oldStore ?? store,
        current: store,
      );
      await chunkedBackendUpgradeDrained(upgrade);
      await upgrade.dispose();
    }

    test('many small objects', () async {
      await holdObjectsLaw(
        '$label, drain of',
        5,
        (count) async => drain,
        stores: stores,
        before: (count) async {
          store = await create();
          await _plantMany(store, count);
        },
      );
      expect((await store.head('k000000'))!.size, 8);
      expect(await store.exists('k000000__manifest'), isFalse);
    }, timeout: t(60));

    test('a page of a listing over many small objects', () async {
      await holdObjectsLaw('$label over 1.0.0 chunks, listPage of', 5, (
        count,
      ) async {
        store = await create();
        await _plantMany(store, count);
        final upgrade = ChunkedBackendUpgrade(oldStore: store, current: store);
        addTearDown(upgrade.dispose);
        await chunkedBackendUpgradeDrained(upgrade);
        return () async {
          final page = await upgrade.listPage('', limit: 4);
          expect(page.entries, hasLength(4));
        };
      }, stores: (stores.$1, stores.$2 * 3));
    }, timeout: t(60));

    // The application chose the size of a chunk.
    test('one object in one large chunk', () async {
      await holdBytesLaw(
        '$label, drain of a chunk of',
        5,
        (size) async => drain,
        before: (size) async {
          store = await (createForChunk ?? create)();
          oldStore = await createOldForChunk?.call();
          await _plant(oldStore ?? store, 'a', bytesBy(size, _byte));
        },
      );
      expect((await store.head('a'))!.size, _largeChunk);
      expect(await (oldStore ?? store).exists('a__manifest'), isFalse);
    }, timeout: t(60));
  });
}

int _byte(int i) => i * 7 + 3;

const int _largeChunk = 16 * 1024 * 1024;

/// A store in parts of [partSize] bytes. It hands over a part as the one list it
/// holds: a store's own copy of a large chunk in one step would be measured as
/// the drain's.
Future<StorageBackend> _parts(int partSize) async => endsWithTest(
  PartStoreBackend(
    store: TurningPartStore(maxValueBytes: partSize),
    partSize: partSize,
  ),
);

Future<void> _plantMany(StorageBackend store, int count) async {
  for (var i = 0; i < count; i++) {
    await _plant(store, 'k${'$i'.padLeft(6, '0')}', bytesBy(8, _byte));
  }
}

/// Writes [body] as 1.0.0 stored it under [key], in one chunk.
Future<void> _plant(StorageBackend store, String key, Uint8List body) async {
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
