/// How often each loop over a large body or a large store asks for a turn of the
/// event loop, as numbers.
///
/// A loop that loses its ask, or whose pieces grow, asks less often, and the
/// number here is then wrong: on every machine and in every compiler, and also
/// for a loop too quick for any clock. Each number stands here written out, with
/// the loops it counts, and never comes from a constant of `lib/`, which would
/// move with the defect. Whoever changes a loop changes its number and its line.
///
/// What it does not see is a loop that never had an ask, or a step that no loop of
/// cellar's takes. The law of blocking_battery.dart is for those.
library;

import 'dart:math';
import 'dart:typed_data';

import 'package:cellar/cellar.dart';
import 'package:cellar/src/decorators/chunked_upgrade/chunked_backend_upgrade.dart';
import 'package:cellar/src/decorators/encrypted/sealed/overwrite.dart';
import 'package:cellar/src/decorators/encrypted/store/stream_cipher.dart';
import 'package:cellar/src/foundation/bytes_in_turns.dart';
import 'package:cellar/src/foundation/crc32.dart';
import 'package:cellar/src/foundation/sort_in_turns.dart';
import 'package:test/test.dart';

import '../../tool/compat/api_2/encryptor.dart';
import '../../tool/compat/core/test_encryptor.dart';
import '../harness/asks.dart';
import '../harness/bytes_by.dart';
import '../harness/in_memory_backend.dart';
import '../harness/test_encryption.dart';
import '../harness/test_scoped_store.dart' show endsWithTest;
import '../harness/test_seal_ciphers.dart';
import '../harness/timeouts.dart';
import 'blocking_battery.dart' show BlockingStore, fillStore, partStoreOfTurns;
import 'chunk_drain_blocking_battery.dart' show plantOldChunk;

const int _kibibyte = 1024;
const int _mebibyte = 1024 * _kibibyte;

/// Holds one call of each kind over the stores that [create] makes to its asks: for
/// a body of 64 KiB and one of 16 MiB, and for 512 objects and 8,192. A call whose
/// loops another row counts has no number, and is left out.
void runAsksBattery(
  String label,
  Future<BlockingStore> Function() create, {
  (int, int)? write,
  (int, int)? read,
  (int, int)? encryptedWrite,
  (int, int)? encryptedRead,
  (int, int)? open,
  (int, int)? list,
}) {
  void body(
    String name,
    (int, int)? asks,
    Future<void> Function(Cellar cellar, String key, Uint8List body) call, {
    required bool encrypted,
  }) {
    if (asks == null) return;
    test(name, () async {
      final cellar = (await create())(
        encryption: encrypted
            ? testEncryption(cipher: quickCipher, chunkSize: 64 * _kibibyte)
            : null,
      );
      await cellar.open();
      Future<int> of(int size) async {
        final body = _data(size);
        await cellar.write('$size', body);
        return asksOf(() => call(cellar, '$size', body));
      }

      expect((await of(64 * _kibibyte), await of(16 * _mebibyte)), asks);
    }, timeout: t(30));
  }

  Future<void> writing(Cellar cellar, String key, Uint8List body) =>
      cellar.write(key, body);
  Future<void> reading(Cellar cellar, String key, Uint8List _) =>
      cellar.read(key);

  group('asks for a turn, over $label', () {
    body('a write', write, writing, encrypted: false);
    body('a read', read, reading, encrypted: false);
    body('an encrypted write', encryptedWrite, writing, encrypted: true);
    body('an encrypted read', encryptedRead, reading, encrypted: true);
    if (open == null && list == null) return;

    test('an open and a list', () async {
      final store = await create();
      Future<(int, int)> of(int count) async {
        await fillStore(store, count);
        final cellar = store();
        final opened = await asksOf(cellar.open);
        return (opened, await asksOf(() => cellar.list('')));
      }

      final (smallOpen, smallList) = await of(512);
      final (largeOpen, largeList) = await of(8192);
      if (open != null) expect((smallOpen, largeOpen), open, reason: 'open');
      if (list != null) expect((smallList, largeList), list, reason: 'list');
    }, timeout: t(60));
  });
}

/// The calls over the part store engine, with parts of 1 MiB.
void runPartStoreAsksBattery() => runAsksBattery(
  'PartStoreBackend',
  partStoreOfTurns,
  // The copy and the sum of each of the 16 parts: 16 x 15.
  write: (0, 240),
  // The sum of each part, 16 x 15, and the join of the parts, 16 x (15 + 1).
  read: (0, 496),
  // A seal for each of 256 chunks and the end: 257. A sealed chunk is 16 bytes
  // longer than a slice, so the 240 that lie whole in a part ask once in the copy
  // and once in the join; and the join asks after each of its 273 pieces.
  encryptedWrite: (6, 1010),
  // The sum of each part, 16 x 15, and each of the 256 chunks once it is open.
  encryptedRead: (1, 496),
  // The sort of the answer: 8 runs, and 3 merges of 8,192 names by 256.
  list: (1, 104),
);

/// The reads and the upgrade of what 1.0.0 stored, and a sealed range.
void runOldStoreAsksBattery() {
  group('asks for a turn', () {
    test('the read of what 1.0.0 encrypted, in 1,024 chunks', () async {
      final cipher = StreamCipher(compatEncryptionV2().encryptorFormat!);
      final body = testEncryptBytes(_data(64 * _kibibyte), testEncryptionKey);
      // After each chunk but the last: 1,023. The body with its header and the
      // chunks' sums is longer than 64 KiB, so its copy asks once.
      expect(
        await asksOf(
          () => cipher.decrypting('a', Stream.value(body)).drain<void>(),
        ),
        1024,
      );
    }, timeout: t(10));

    test('a range of a sealed object, of 16 chunks', () async {
      final backend = encryptedOver(
        InMemoryBackend(),
        encryption: testEncryption(
          cipher: quickCipher,
          chunkSize: 64 * _kibibyte,
        ),
      );
      addTearDown(backend.dispose);
      await backend.write('a', _data(_mebibyte));
      // After each chunk, which is copied and overwritten by then.
      expect(
        await asksOf(() => backend.readRange('a', start: 0, length: _mebibyte)),
        16,
      );
    }, timeout: t(10));

    test('the drain of 512 small objects, and a page of a listing '
        'after it', () async {
      final store = endsWithTest(InMemoryBackend());
      for (var i = 0; i < 512; i++) {
        await plantOldChunk(store, 'k${'$i'.padLeft(4, '0')}', _data(8));
      }
      late ChunkedBackendUpgrade upgrade;
      final drain = await asksOf(() async {
        upgrade = ChunkedBackendUpgrade(oldStore: store, current: store);
        await chunkedBackendUpgradeDrained(upgrade);
      });
      addTearDown(upgrade.dispose);
      // After each object: 512. The listing of 1,024 old records by 256, and of
      // the 512 objects that stand after the first pass: 4 + 2. One run sorted,
      // and what is left of it to move, by 256: 1 + 2.
      expect(drain, 521);
      // The old store's listing and the current one's, each of 512 by 256, and one
      // run sorted.
      expect(await asksOf(() => upgrade.listPage('', limit: 4)), 5);
    }, timeout: t(30));

    test('the drain of one object in one chunk of 1 MiB', () async {
      final old = endsWithTest(InMemoryBackend());
      final current = endsWithTest(InMemoryBackend());
      await plantOldChunk(old, 'a', _data(_mebibyte));
      // The sum of what is copied and of the copy read again: 2 x 15. After the
      // object, and after the run of one name: 2.
      expect(
        await asksOf(() async {
          final upgrade = ChunkedBackendUpgrade(
            oldStore: old,
            current: current,
          );
          await chunkedBackendUpgradeDrained(upgrade);
          await upgrade.dispose();
        }),
        32,
      );
    }, timeout: t(10));
  });
}

/// The loops of `foundation/` and the overwrite, each alone.
void runLoopAsksBattery() {
  group('asks for a turn', () {
    test('the sum of 1 MiB', () async {
      final bytes = _data(_mebibyte);
      // Between the 16 slices of 64 KiB.
      expect(await asksOf(() => addInTurns(Crc32(), bytes)), 15);
    }, timeout: t(10));

    test('a copy of 1 MiB', () async {
      final bytes = _data(_mebibyte);
      // Between the 16 slices of 64 KiB, copied and summed in one pass.
      expect(await asksOf(() => copyInTurns(bytes, 0, _mebibyte, Crc32())), 15);
    }, timeout: t(10));

    test('a join of 16 pieces of 64 KiB', () async {
      final pieces = [for (var i = 0; i < 16; i++) _data(64 * _kibibyte)];
      // After each piece.
      expect(await asksOf(() => joinInTurns(pieces)), 16);
    }, timeout: t(10));

    test('the overwrite of 1 MiB', () async {
      final bytes = _data(_mebibyte);
      // After each of the 16 blocks of 64 KiB.
      expect(await asksOf(() => overwriteInTurns([bytes])), 16);
    }, timeout: t(10));

    // After each of the 8 runs of 1,024 names, and at every 256th name of the
    // three merges that all 8,192 go through: 8 + 3 x 32, whatever the order.
    for (final (order, names) in [
      ('in no order', _names(8192)),
      ('in order', _names(8192)..sort()),
    ]) {
      test('a sort of 8,192 names $order', () async {
        expect(
          await asksOf(() => sortInTurns(names, (a, b) => a.compareTo(b))),
          104,
        );
      }, timeout: t(10));
    }
  });
}

List<String> _names(int count) {
  final random = Random(7);
  return [for (var i = 0; i < count; i++) '${random.nextInt(1 << 30)}'];
}

Uint8List _data(int length) => bytesBy(length, (i) => i * 7 + 3);
