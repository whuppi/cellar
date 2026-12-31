import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/src/contract/object_info.dart' show UnboundObjectInfo;
import 'package:cellar/src/decorators/chunked_upgrade/chunked_backend_upgrade.dart'
    show chunkedBackendUpgradeDrained;
import 'package:cellar/src/foundation/crc32.dart';
import 'package:cellar/src/foundation/event_loop/event_loop.dart';
import 'package:cellar/src/foundation/event_loop/loop_share.dart';
import 'package:cellar/src/rules/reserved_metadata.dart' show metaCarriedEtag;
import 'package:test/test.dart';

import '../../tool/compat/api_2/encryptor.dart';
import '../../tool/compat/core/test_encryptor.dart';
import '../harness/fixture_law.dart';
import '../harness/in_memory_backend.dart';
import '../harness/no_timers.dart';
import '../harness/test_encryption.dart';
import '../harness/timeouts.dart';
import 'encrypted_chunk_record.dart';
import '../harness/forwarding_part_store.dart';

Future<void> _oldObject(
  StorageBackend old,
  String key,
  List<int> bytes, {
  int generation = 0,
  String contentType = 'application/octet-stream',
  Map<String, String> metadata = const {},
}) async {
  final data = Uint8List.fromList(bytes);
  await old.write(
    '${key}__g${generation}__c0',
    data,
    WriteOptions(contentType: contentType),
  );
  await old.write(
    '${key}__manifest',
    Uint8List(0),
    WriteOptions(
      contentType: contentType,
      metadata: {
        ...metadata,
        'generation': '$generation',
        'chunkCount': '1',
        'totalSize': '${data.length}',
      },
    ),
  );
}

final class _WalkingStore extends InMemoryBackend {
  int walks = 0;

  @override
  Stream<ObjectEntry> walk(String prefix, {bool withInfo = false}) {
    walks++;
    return super.walk(prefix, withInfo: withInfo);
  }
}

/// A store whose record of every object does not describe its body, as a
/// filesystem answers for a body that another program changed.
final class _UnboundStore extends ForwardingBackend {
  _UnboundStore(super.inner);

  @override
  BackendCapabilities get capabilities => inner.capabilities;

  ObjectInfo? _unbound(ObjectInfo? info) => info == null
      ? null
      : UnboundObjectInfo(
          key: info.key,
          size: info.size,
          storedBytes: info.storedBytes,
          contentType: info.contentType,
          metadata: info.metadata,
          lastModified: info.lastModified,
          encrypted: info.encrypted,
          etag: info.etag,
          agedFrom: info.agedFrom,
          seal: info.seal,
          namesAnotherBody: true,
        );

  @override
  Future<ObjectInfo?> head(String key) async => _unbound(await inner.head(key));

  @override
  Future<ListPage> listPage(
    String prefix, {
    String? cursor,
    required int limit,
    bool withInfo = false,
  }) async {
    final page = await inner.listPage(
      prefix,
      cursor: cursor,
      limit: limit,
      withInfo: withInfo,
    );
    return ListPage(
      cursor: page.cursor,
      entries: [
        for (final entry in page.entries)
          ObjectEntry(
            key: entry.key,
            storedBytes: entry.storedBytes,
            lastModified: entry.lastModified,
            info: _unbound(entry.info),
          ),
      ],
    );
  }
}

void runChunkRungBattery() {
  tearDown(() => debugEveryAskTurns = null);

  group('F12: the chunk rung keeps what it cannot prove is old', () {
    test(
      'two stores: a reserved-shaped app key survives drains and opens',
      () async {
        final old = InMemoryBackend();
        final current = InMemoryBackend();
        final first = ChunkedBackendUpgrade(oldStore: old, current: current);
        await chunkedBackendUpgradeDrained(first);
        await first.write('song__g1__c2', Uint8List.fromList([1, 2, 3]));
        await first.write(
          'song__manifest',
          Uint8List.fromList([4, 5, 6]),
          const WriteOptions(
            contentType: 'app/type',
            metadata: {'generation': '0', 'chunkCount': '1', 'totalSize': '3'},
          ),
        );
        await first.dispose();

        final second = ChunkedBackendUpgrade(oldStore: old, current: current);
        await chunkedBackendUpgradeDrained(second);
        expect(await second.exists('song__g1__c2'), isTrue);
        expect(
          await second.read('song__g1__c2'),
          Uint8List.fromList([1, 2, 3]),
        );
        expect(await second.exists('song__manifest'), isTrue);
        expect(
          await second.read('song__manifest'),
          Uint8List.fromList([4, 5, 6]),
        );
        expect(
          (await second.head('song__manifest'))!.metadata['totalSize'],
          '3',
        );
        expect(
          await second.walk('').map((e) => e.key).toList(),
          containsAll(['song__g1__c2', 'song__manifest']),
        );
        await second.dispose();

        final third = ChunkedBackendUpgrade(oldStore: old, current: current);
        await chunkedBackendUpgradeDrained(third);
        expect(await third.read('song__g1__c2'), Uint8List.fromList([1, 2, 3]));
        expect(
          await third.read('song__manifest'),
          Uint8List.fromList([4, 5, 6]),
        );
        await third.dispose();
        await old.dispose();
        await current.dispose();
      },
      timeout: t(30),
    );

    test(
      'two stores: a plain app object whose metadata looks old stays visible',
      () async {
        final old = InMemoryBackend();
        final current = InMemoryBackend();
        final up = ChunkedBackendUpgrade(oldStore: old, current: current);
        await chunkedBackendUpgradeDrained(up);
        const metadata = {
          'generation': '0',
          'chunkCount': '1',
          'totalSize': '3',
        };
        await up.write(
          'song',
          Uint8List.fromList([1, 2, 3]),
          const WriteOptions(metadata: metadata),
        );
        await up.dispose();

        final again = ChunkedBackendUpgrade(oldStore: old, current: current);
        await chunkedBackendUpgradeDrained(again);
        expect(await again.read('song'), Uint8List.fromList([1, 2, 3]));
        expect((await again.head('song'))!.metadata, metadata);
        expect(await again.walk('').map((e) => e.key).toList(), ['song']);
        await again.dispose();
        await old.dispose();
        await current.dispose();
      },
      timeout: t(30),
    );

    test(
      'one store: a plain app object whose metadata looks old stays visible',
      () async {
        final store = InMemoryBackend();
        final up = ChunkedBackendUpgrade(oldStore: store, current: store);
        await chunkedBackendUpgradeDrained(up);
        const metadata = {
          'generation': '0',
          'chunkCount': '1',
          'totalSize': '3',
        };
        await up.write(
          'song',
          Uint8List.fromList([1, 2, 3]),
          const WriteOptions(metadata: metadata),
        );
        await up.dispose();

        final again = ChunkedBackendUpgrade(oldStore: store, current: store);
        await chunkedBackendUpgradeDrained(again);
        expect(await again.read('song'), Uint8List.fromList([1, 2, 3]));
        expect((await again.head('song'))!.metadata, metadata);
        expect(await again.walk('').map((e) => e.key).toList(), ['song']);
        await again.dispose();
        await store.dispose();
      },
      timeout: t(30),
    );

    test(
      'one store: writes, streams and copies to reserved shapes are refused',
      () async {
        final store = InMemoryBackend();
        final up = ChunkedBackendUpgrade(oldStore: store, current: store);
        addTearDown(up.dispose);
        await chunkedBackendUpgradeDrained(up);
        await up.write('plain', Uint8List.fromList([1]));
        final refused = throwsA(
          isA<InvalidKeyError>().having(
            (e) => e.toString(),
            'reason',
            contains('chunk layout'),
          ),
        );
        for (final key in ['song__manifest', 'song__g1__c2']) {
          await expectLater(up.write(key, Uint8List.fromList([2])), refused);
          await expectLater(up.writeStream(key, Stream.value([2])), refused);
          await expectLater(up.copy('plain', key), refused);
        }
        expect(await up.exists('song__manifest'), isFalse);
        expect(await up.exists('song__g1__c2'), isFalse);
        expect(await up.read('plain'), Uint8List.fromList([1]));
      },
      timeout: t(30),
    );

    test(
      'an old-format write caught between chunks and manifest survives',
      () async {
        final store = InMemoryBackend();
        await store.write('k__g0__c0', Uint8List.fromList([1, 2, 3, 4]));
        final up = ChunkedBackendUpgrade(oldStore: store, current: store);
        await chunkedBackendUpgradeDrained(up);
        expect(await store.exists('k__g0__c0'), isTrue);
        await up.dispose();

        final again = ChunkedBackendUpgrade(oldStore: store, current: store);
        await chunkedBackendUpgradeDrained(again);
        expect(await store.exists('k__g0__c0'), isTrue);
        await again.dispose();
        await store.dispose();
      },
      timeout: t(30),
    );

    test(
      'an orphan chunk goes only when its key is written or deleted',
      () async {
        final store = InMemoryBackend();
        await store.write('w__g0__c0', Uint8List.fromList([1]));
        await store.write('d__g0__c0', Uint8List.fromList([2]));
        await store.write('keep__g0__c0', Uint8List.fromList([3]));
        final up = ChunkedBackendUpgrade(oldStore: store, current: store);
        await chunkedBackendUpgradeDrained(up);
        expect(await store.exists('w__g0__c0'), isTrue);
        expect(await store.exists('d__g0__c0'), isTrue);
        expect(await store.exists('keep__g0__c0'), isTrue);

        await up.write('w', Uint8List.fromList([9, 9]));
        expect(await store.exists('w__g0__c0'), isFalse);
        await up.delete('d');
        expect(await store.exists('d__g0__c0'), isFalse);
        expect(await store.exists('keep__g0__c0'), isTrue);

        await _oldObject(store, 'o', [4, 5]);
        await store.write('o__g1__c0', Uint8List.fromList([6]));
        await up.write('o', Uint8List.fromList([7, 8]));
        expect(await store.exists('o__manifest'), isFalse);
        expect(await store.exists('o__g0__c0'), isFalse);
        expect(await store.exists('o__g1__c0'), isFalse);
        expect(await up.read('o'), Uint8List.fromList([7, 8]));
        await up.dispose();
        await store.dispose();
      },
      timeout: t(30),
    );

    test(
      'the drain of a key removes the chunks its manifest does not name',
      () async {
        final old = InMemoryBackend();
        await _oldObject(old, 'm', [1, 2, 3]);
        await old.write('m__g1__c0', Uint8List.fromList([4]));
        await old.write('untouched__g0__c0', Uint8List.fromList([5]));
        final current = InMemoryBackend();
        final up = ChunkedBackendUpgrade(oldStore: old, current: current);
        await chunkedBackendUpgradeDrained(up);
        expect(await current.read('m'), Uint8List.fromList([1, 2, 3]));
        expect(await old.exists('m__manifest'), isFalse);
        expect(await old.exists('m__g0__c0'), isFalse);
        expect(await old.exists('m__g1__c0'), isFalse);
        expect(await old.exists('untouched__g0__c0'), isTrue);
        await up.dispose();
        await old.dispose();
        await current.dispose();
      },
      timeout: t(30),
    );

    test(
      'one store: an old object with a reserved key stays on its old records',
      () async {
        final store = InMemoryBackend();
        await _oldObject(store, 'a__g0__c0', [1, 2, 3]);
        final up = ChunkedBackendUpgrade(oldStore: store, current: store);
        await chunkedBackendUpgradeDrained(up);
        expect(await store.exists('a__g0__c0__manifest'), isTrue);
        expect(await store.exists('a__g0__c0'), isFalse);
        expect(await up.read('a__g0__c0'), Uint8List.fromList([1, 2, 3]));
        expect(await up.walk('').map((e) => e.key).toList(), ['a__g0__c0']);

        await up.write('a__g0__c0', Uint8List.fromList([4, 5]));
        expect(await up.read('a__g0__c0'), Uint8List.fromList([4, 5]));
        expect(await store.exists('a__g0__c0__manifest'), isTrue);
        expect(await store.exists('a__g0__c0'), isFalse);
        await up.dispose();

        final again = ChunkedBackendUpgrade(oldStore: store, current: store);
        await chunkedBackendUpgradeDrained(again);
        expect(await again.read('a__g0__c0'), Uint8List.fromList([4, 5]));
        await again.delete('a__g0__c0');
        expect(await again.exists('a__g0__c0'), isFalse);
        expect(await store.exists('a__g0__c0__manifest'), isFalse);
        await again.dispose();
        await store.dispose();
      },
      timeout: t(30),
    );

    test(
      'two stores: an old object with a reserved key moves as usual',
      () async {
        final old = InMemoryBackend();
        await _oldObject(old, 'a__g0__c0', [1, 2, 3]);
        final current = InMemoryBackend();
        final up = ChunkedBackendUpgrade(oldStore: old, current: current);
        await chunkedBackendUpgradeDrained(up);
        expect(await current.exists('a__g0__c0'), isTrue);
        expect(await up.read('a__g0__c0'), Uint8List.fromList([1, 2, 3]));
        expect(await old.exists('a__g0__c0__manifest'), isFalse);
        await up.dispose();
        await old.dispose();
        await current.dispose();
      },
      timeout: t(30),
    );
  });

  group('the chunk drain', () {
    test('makes no timer', () async {
      final old = InMemoryBackend();
      await _oldObject(old, 'k', [1, 2, 3]);
      final current = InMemoryBackend();
      await withoutTimers(() async {
        final up = ChunkedBackendUpgrade(oldStore: old, current: current);
        await chunkedBackendUpgradeDrained(up);
        await up.dispose();
      });
      expect(await current.read('k'), Uint8List.fromList([1, 2, 3]));
      await old.dispose();
      await current.dispose();
    }, timeout: t(30));

    test('lets the event loop turn before all is moved', () async {
      final old = InMemoryBackend();
      for (var i = 0; i < 50; i++) {
        await _oldObject(old, 'k$i', [i]);
      }
      final current = InMemoryBackend();
      var asks = 0;
      debugEveryAskTurns = () => asks++;
      final up = ChunkedBackendUpgrade(oldStore: old, current: current);
      await eventLoopTurn();
      expect(
        current.objectCount,
        lessThan(50),
        reason: 'the drain yielded before moving every old object',
      );
      await chunkedBackendUpgradeDrained(up);
      expect(current.objectCount, 50);
      expect(asks, greaterThanOrEqualTo(50), reason: 'it asks at every object');
      await up.dispose();
      await old.dispose();
      await current.dispose();
    }, timeout: t(30));

    test('takes no turn for an object while none is due', () async {
      final old = InMemoryBackend();
      const count = 400;
      for (var i = 0; i < count; i++) {
        await _oldObject(old, 'k$i', [i]);
      }
      final current = InMemoryBackend();
      var over = false;
      var turns = 0;
      Future<void> countTurns() async {
        while (!over) {
          await eventLoopTurn();
          turns++;
        }
      }

      final clock = Stopwatch()..start();
      final counting = countTurns();
      final up = ChunkedBackendUpgrade(oldStore: old, current: current);
      await chunkedBackendUpgradeDrained(up);
      over = true;
      await counting;
      // One turn in a share at most, so the bound is right on any machine.
      final shares =
          clock.elapsedMicroseconds ~/ LoopShare.share.inMicroseconds;
      expect(current.objectCount, count);
      expect(turns, lessThanOrEqualTo(shares + 3));
      await up.dispose();
      await old.dispose();
      await current.dispose();
    }, timeout: t(30));

    test('walks the old store once per pass, not once per object', () async {
      final old = _WalkingStore();
      for (var i = 0; i < 200; i++) {
        await _oldObject(old, 'k$i', [i]);
      }
      old.walks = 0;
      final current = InMemoryBackend();
      final up = ChunkedBackendUpgrade(oldStore: old, current: current);
      await chunkedBackendUpgradeDrained(up);
      expect(old.walks, lessThanOrEqualTo(3));
      expect(old.walks, lessThan(200));
      expect(current.objectCount, 200);
      await up.dispose();
      await old.dispose();
      await current.dispose();
    }, timeout: t(60));
  });

  group('a name the old manifest keeps for its caller', () {
    final body = Uint8List.fromList([1, 2, 3, 4, 5, 6, 7, 8]);
    final crc = Crc32.text(Crc32.of(body));

    test(
      'moves into a part store that keeps checksums, and verify passes',
      () async {
        final old = InMemoryBackend();
        final current = PartStoreBackend(
          store: ForwardingPartStore.memory(maxValueBytes: 64 * 1024),
          partSize: 64,
          checksum: true,
        );
        await _oldObject(old, 'checked', body, metadata: {'cellar.crc32': crc});
        final upgrade = ChunkedBackendUpgrade(oldStore: old, current: current);
        try {
          await chunkedBackendUpgradeDrained(upgrade);
          expect(await current.read('checked'), body);
          expect(
            await current.capabilities.verifier!.verify('checked'),
            VerifyOutcome.verified,
          );
          expect(await old.head('checked__manifest'), isNull);
        } finally {
          await upgrade.dispose();
          await old.dispose();
          await current.dispose();
        }
      },
      timeout: t(30),
    );
  });

  test('an object moved into an encrypted store keeps its seal in head, in a '
      'listing and in a walk', () async {
    final old = InMemoryBackend();
    final memory = InMemoryBackend();
    final current = encryptedOver(memory);
    await _oldObject(old, 'k', [1, 2, 3], metadata: {'who': 'ada'});
    final upgrade = ChunkedBackendUpgrade(oldStore: old, current: current);
    try {
      await chunkedBackendUpgradeDrained(upgrade);
      final below = (await current.head('k'))!;
      expect(below.seal, isNotNull, reason: 'the move sealed the object');

      final seen = (await upgrade.head('k'))!;
      expect(seen.encrypted, isTrue);
      expect(seen.metadata, {'who': 'ada'});
      expect(seen.seal, below.seal);
      final page = await upgrade.listPage('', limit: 10, withInfo: true);
      expect(page.entries.single.info, seen);
      final walked = await upgrade.walk('', withInfo: true).toList();
      expect(walked.single.info, seen);
    } finally {
      await upgrade.dispose();
      await current.dispose();
      await memory.dispose();
      await old.dispose();
    }
  }, timeout: t(10));

  test('a moved object whose record does not describe its body is told so in '
      'head and in a listing', () async {
    final old = InMemoryBackend();
    final memory = InMemoryBackend();
    await _oldObject(old, 'k', [1, 2, 3], metadata: {'who': 'ada'});
    final upgrade = ChunkedBackendUpgrade(
      oldStore: old,
      current: _UnboundStore(memory),
    );
    try {
      await chunkedBackendUpgradeDrained(upgrade);
      expect(
        (await memory.head('k'))!.metadata,
        contains(metaCarriedEtag),
        reason: 'the name whose removal makes a new info',
      );

      final marked = isA<UnboundObjectInfo>()
          .having((info) => info.namesAnotherBody, 'namesAnotherBody', isTrue)
          .having((info) => info.metadata, 'metadata', {'who': 'ada'});
      expect(await upgrade.head('k'), marked);
      final page = await upgrade.listPage('', limit: 10, withInfo: true);
      expect(page.entries.single.info, marked);
    } finally {
      await upgrade.dispose();
      await memory.dispose();
      await old.dispose();
    }
  }, timeout: t(10));

  group('the 1.0.0 encrypted chunk record', () {
    test('the object reads back byte for byte', () async {
      final store = InMemoryBackend();
      await store.write('k-1__g0__c0', base64Decode(encryptedChunkBodyBase64));
      await store.write(
        'k-1__manifest',
        Uint8List(0),
        WriteOptions(
          contentType: encryptedChunkContentType,
          metadata: encryptedChunkManifestMetadata,
        ),
      );
      final upgrade = ChunkedBackendUpgrade(oldStore: store, current: store);
      final encrypted = encryptedOver(
        upgrade,
        encryption: testEncryption(
          encryptorFormat: testEncryptorFormat(
            encryptor: const TestObjectEncryptorV2(),
            key: testEncryptionKey,
          ),
        ),
      );
      try {
        await chunkedBackendUpgradeDrained(upgrade);
        await expectStoreLine(encrypted, encryptedChunkObjects);
        for (final obj in encryptedChunkObjects) {
          final whole = await encrypted.read(obj.key);
          expect(
            await encrypted.readRange(obj.key, start: 0, length: obj.size),
            whole,
            reason: '${obj.key} whole range',
          );
          if (obj.size > 0) {
            expect(
              await encrypted.readRange(
                obj.key,
                start: 1,
                length: obj.size - 1,
              ),
              whole.sublist(1),
              reason: '${obj.key} tail range',
            );
          }
        }
      } finally {
        await encrypted.dispose();
        await upgrade.dispose();
        await store.dispose();
      }
    }, timeout: t(30));
  });
}
