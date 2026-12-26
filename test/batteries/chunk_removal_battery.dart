import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/src/decorators/chunked_upgrade/chunked_backend_upgrade.dart'
    show chunkedBackendUpgradeDrained;
import 'package:cellar/src/testing/same_key/same_key_conformance.dart';
import 'package:test/test.dart';

import '../harness/in_memory_backend.dart';
import '../harness/test_encryption.dart';
import '../harness/timeouts.dart';
import 'chunk_drain_race_battery.dart'
    show
        GatedStore,
        FailingManifests,
        WalkCount,
        WalkingStore,
        walkGateKey,
        writeOldTwoChunks,
        keysOf;

/// An old store that fails its reads once [failReads] is set, and that a
/// mutation can set it on. [rewrite] runs once, after the [rewriteAt]th head
/// of a manifest, and the head still answers the object it read.
final class FlakyStore extends ForwardingBackend {
  FlakyStore(super.inner);

  bool failAfterMutation = false;
  bool failReads = false;
  int manifestHeads = 0;
  int rewriteAt = 0;
  Future<void> Function()? rewrite;

  @override
  BackendCapabilities get capabilities => inner.capabilities;

  void _failRead(String key) {
    if (failReads) throw WriteError(key, cause: 'a failing read');
  }

  void _mutated() {
    if (failAfterMutation) failReads = true;
  }

  @override
  Future<ObjectInfo?> head(String key) async {
    _failRead(key);
    final info = await inner.head(key);
    if (key.endsWith('__manifest')) {
      manifestHeads++;
      final hook = rewrite;
      if (manifestHeads == rewriteAt && hook != null) {
        rewrite = null;
        await hook();
      }
    }
    return info;
  }

  @override
  Future<bool> exists(String key) async {
    _failRead(key);
    return inner.exists(key);
  }

  @override
  Future<ListPage> listPage(
    String prefix, {
    String? cursor,
    required int limit,
    bool withInfo = false,
  }) async {
    _failRead(prefix);
    return inner.listPage(
      prefix,
      cursor: cursor,
      limit: limit,
      withInfo: withInfo,
    );
  }

  @override
  Stream<ObjectEntry> walk(String prefix, {bool withInfo = false}) {
    if (failReads) {
      return Stream<ObjectEntry>.error(
        WriteError(prefix, cause: 'a failing read'),
      );
    }
    return inner.walk(prefix, withInfo: withInfo);
  }

  @override
  Future<void> write(
    String key,
    Uint8List bytes, [
    WriteOptions options = const WriteOptions(),
  ]) async {
    await inner.write(key, bytes, options);
    _mutated();
  }

  @override
  Future<void> delete(String key, {String? ifMatch}) async {
    await inner.delete(key, ifMatch: ifMatch);
    _mutated();
  }

  @override
  Future<void> replaceMetadata(
    String key, {
    String? contentType,
    Map<String, String> metadata = const {},
    String? ifMatch,
  }) async {
    await inner.replaceMetadata(
      key,
      contentType: contentType,
      metadata: metadata,
      ifMatch: ifMatch,
    );
    _mutated();
  }
}

/// A store that reports the object at [_key] as corrupted when it is read.
final class VerifyingStore extends ForwardingBackend {
  VerifyingStore(super.inner, this._key);

  final String _key;

  @override
  BackendCapabilities get capabilities => inner.capabilities;

  @override
  Future<Uint8List> read(String key) {
    if (key == _key) throw CorruptedObjectError(key, cause: 'a bad checksum');
    return inner.read(key);
  }

  @override
  Stream<List<int>> readStream(String key) {
    if (key == _key) {
      return Stream.error(CorruptedObjectError(key, cause: 'a bad checksum'));
    }
    return inner.readStream(key);
  }
}

/// A store whose heads of objects date from [_at], as the old layer reads
/// their manifests.
final class FixedTimeStore extends ForwardingBackend {
  FixedTimeStore(super.inner, this._at);

  final DateTime _at;

  @override
  BackendCapabilities get capabilities => inner.capabilities;

  @override
  Future<ObjectInfo?> head(String key) async {
    final info = await inner.head(key);
    if (info == null) return null;
    return ObjectInfo(
      key: info.key,
      size: info.size,
      storedBytes: info.storedBytes,
      contentType: info.contentType,
      metadata: info.metadata,
      lastModified: _at,
      encrypted: info.encrypted,
      etag: info.etag,
      agedFrom: info.agedFrom,
    );
  }
}

typedef _Stale = ({
  ChunkedBackendUpgrade up,
  InMemoryBackend oldInner,
  GatedStore current,
});

/// An old object `k` beside a current object of the same key: the old
/// manifest was never removed. The drain at open skips `k`, which the gate
/// refuses, and the current object is written after it.
Future<_Stale> _staleSetup() async {
  final oldInner = InMemoryBackend();
  await writeOldTwoChunks(oldInner, 'k', 0);
  final current = GatedStore(InMemoryBackend())..refuseWrites = true;
  final up = ChunkedBackendUpgrade(oldStore: oldInner, current: current);
  await chunkedBackendUpgradeDrained(up);
  current.refuseWrites = false;
  await current.inner.write('k', Uint8List.fromList([9, 9]));
  return (up: up, oldInner: oldInner, current: current);
}

void runChunkRemovalBattery() {
  group('a removal that keeps failing', () {
    test(
      'ends the drain on no object: the rest moves and the count is one',
      () async {
        final inner = InMemoryBackend();
        await writeOldTwoChunks(inner, 'a', 0);
        await writeOldTwoChunks(inner, 'b', 0);
        final old = FailingManifests(inner)
          ..failing = true
          ..onlyKey = 'a__manifest';
        final current = InMemoryBackend();
        final notices = <String>[];
        final up = ChunkedBackendUpgrade(
          oldStore: old,
          current: current,
          onNotice: (notice) => notices.add(notice.message),
        );
        await chunkedBackendUpgradeDrained(up);
        expect(await current.read('b'), [1, 2, 3, 4]);
        expect(await current.read('a'), [1, 2, 3, 4]);
        expect(await up.read('a'), [1, 2, 3, 4]);
        expect(notices.single, contains('2 were moved'));
        await up.dispose();
      },
      timeout: t(30),
    );
  });

  group('a store that fails its reads after a commit', () {
    test('a write returns once its record is written', () async {
      final inner = InMemoryBackend();
      await writeOldTwoChunks(inner, 'k', 0);
      final old = FlakyStore(inner)..failAfterMutation = true;
      final current = GatedStore(InMemoryBackend())..refuseWrites = true;
      final up = ChunkedBackendUpgrade(oldStore: old, current: current);
      await chunkedBackendUpgradeDrained(up);
      current.refuseWrites = false;
      await up.write('k', Uint8List.fromList([9]));
      old.failReads = false;
      expect(await up.read('k'), [9]);
      await up.dispose();
    }, timeout: t(30));

    test('a delete returns once its current object is gone', () async {
      final inner = InMemoryBackend();
      await writeOldTwoChunks(inner, 'k', 0);
      final old = FlakyStore(inner)..failAfterMutation = true;
      final current = GatedStore(InMemoryBackend())..refuseWrites = true;
      final up = ChunkedBackendUpgrade(oldStore: old, current: current);
      await chunkedBackendUpgradeDrained(up);
      current.refuseWrites = false;
      await current.inner.write('k', Uint8List.fromList([9, 9]));
      await up.delete('k');
      old.failReads = false;
      expect(await up.exists('k'), isFalse);
      await up.dispose();
      final again = ChunkedBackendUpgrade(
        oldStore: inner,
        current: current.inner,
      );
      await chunkedBackendUpgradeDrained(again);
      expect(await keysOf(inner), isEmpty);
      expect(await keysOf(current.inner), isEmpty);
      await again.dispose();
    }, timeout: t(30));

    test(
      'a write of a reserved old object returns when its chunk reap fails',
      () async {
        final inner = InMemoryBackend();
        await writeOldTwoChunks(inner, 'a__g0__c0', 0);
        final store = FlakyStore(inner)..failAfterMutation = true;
        final up = ChunkedBackendUpgrade(oldStore: store, current: store);
        await chunkedBackendUpgradeDrained(up);
        await up.write('a__g0__c0', Uint8List.fromList([9]));
        store.failReads = false;
        expect(await up.read('a__g0__c0'), [9]);
        await up.dispose();
      },
      timeout: t(30),
    );
  });

  group('a delete that a rewritten manifest makes conflict', () {
    test('names the caller\'s key and etag', () async {
      final inner = InMemoryBackend();
      await writeOldTwoChunks(inner, 'k', 0);
      final old = FlakyStore(inner);
      final current = GatedStore(InMemoryBackend())..refuseWrites = true;
      final up = ChunkedBackendUpgrade(oldStore: old, current: current);
      await chunkedBackendUpgradeDrained(up);
      current.refuseWrites = false;
      final etag = (await up.head('k'))!.etag!;
      old
        ..manifestHeads = 0
        ..rewriteAt = 1
        ..rewrite = () => writeOldTwoChunks(inner, 'k', 1);
      await expectLater(
        up.delete('k', ifMatch: etag),
        throwsA(
          isA<PreconditionFailedError>()
              .having((e) => e.key, 'key', 'k')
              .having((e) => e.expected, 'expected', etag),
        ),
      );
      await up.dispose();
    }, timeout: t(30));

    test(
      'without a condition is retried, and the new object is removed whole',
      () async {
        final inner = InMemoryBackend();
        await writeOldTwoChunks(inner, 'k', 0);
        final old = FlakyStore(inner);
        final current = GatedStore(InMemoryBackend())..refuseWrites = true;
        final up = ChunkedBackendUpgrade(oldStore: old, current: current);
        await chunkedBackendUpgradeDrained(up);
        current.refuseWrites = false;
        old
          ..manifestHeads = 0
          ..rewriteAt = 2
          ..rewrite = () => writeOldTwoChunks(inner, 'k', 1);
        await up.delete('k');
        expect(await up.exists('k'), isFalse);
        expect(await keysOf(inner), isEmpty);
        await up.dispose();
      },
      timeout: t(30),
    );
  });

  group('a move that finds its object changed', () {
    test(
      'starts again and moves the new object, never writing the old layout',
      () async {
        final inner = InMemoryBackend();
        await writeOldTwoChunks(inner, 'k', 0);
        final old = FlakyStore(inner);
        final current = GatedStore(InMemoryBackend())..refuseWrites = true;
        final up = ChunkedBackendUpgrade(oldStore: old, current: current);
        await chunkedBackendUpgradeDrained(up);
        current.refuseWrites = false;
        old
          ..manifestHeads = 0
          ..rewriteAt = 3
          ..rewrite = () => writeOldTwoChunks(inner, 'k', 1);
        await up.replaceMetadata('k', metadata: {'a': 'b'});
        expect(await current.exists('k'), isTrue);
        expect((await up.head('k'))!.metadata, {'a': 'b'});
        expect(await up.read('k'), [1, 2, 3, 4]);
        await up.dispose();
      },
      timeout: t(30),
    );
  });

  group('a copy the store refuses to read back', () {
    test(
      'is deleted, the old object stays, and the drain moves the rest',
      () async {
        final inner = InMemoryBackend();
        await writeOldTwoChunks(inner, 'a', 0);
        await writeOldTwoChunks(inner, 'b', 0);
        final copies = InMemoryBackend();
        final notices = <String>[];
        final up = ChunkedBackendUpgrade(
          oldStore: inner,
          current: VerifyingStore(copies, 'a'),
          onNotice: (notice) => notices.add(notice.message),
        );
        await chunkedBackendUpgradeDrained(up);
        expect(await copies.exists('a'), isFalse);
        expect(await copies.read('b'), [1, 2, 3, 4]);
        expect(await up.read('a'), [1, 2, 3, 4]);
        expect(notices.single, contains('1 could not be moved'));
        await up.dispose();
      },
      timeout: t(30),
    );
  });

  group('a listing across another instance', () {
    test('omits a key that instance deletes between the two passes', () async {
      final inner = InMemoryBackend();
      await writeOldTwoChunks(inner, 'k', 0);
      final shared = InMemoryBackend();
      final current = GatedStore(shared)..refuseWrites = true;
      final up = ChunkedBackendUpgrade(oldStore: inner, current: current);
      await chunkedBackendUpgradeDrained(up);
      current
        ..refuseWrites = false
        ..beforeWalk = () async {
          final other = ChunkedBackendUpgrade(oldStore: inner, current: shared);
          await chunkedBackendUpgradeDrained(other);
          await other.delete('k');
          await other.dispose();
        };
      expect(await up.walk('').map((e) => e.key).toList(), isEmpty);
      await up.dispose();
    }, timeout: t(30));
  });

  group('an object beside a stale manifest', () {
    test('reads as its current object under every operation', () async {
      final checks = <(String, Future<void> Function(_Stale))>[
        (
          'head',
          (s) async {
            expect((await s.up.head('k'))!.size, 2);
          },
        ),
        (
          'read',
          (s) async {
            expect(await s.up.read('k'), [9, 9]);
          },
        ),
        (
          'readRange',
          (s) async {
            expect(await s.up.readRange('k', start: 0, length: 2), [9, 9]);
          },
        ),
        (
          'readStream',
          (s) async {
            expect(await s.up.readStream('k').expand((c) => c).toList(), [
              9,
              9,
            ]);
          },
        ),
        (
          'exists',
          (s) async {
            expect(await s.up.exists('k'), isTrue);
          },
        ),
        (
          'walk',
          (s) async {
            expect(await s.up.walk('').map((e) => e.key).toList(), ['k']);
          },
        ),
        (
          'write',
          (s) async {
            await s.up.write('k', Uint8List.fromList([7]));
            expect(await s.up.read('k'), [7]);
          },
        ),
        (
          'writeStream',
          (s) async {
            await s.up.writeStream('k', Stream.value([7]));
            expect(await s.up.read('k'), [7]);
          },
        ),
        (
          'replaceMetadata',
          (s) async {
            await s.up.replaceMetadata('k', metadata: {'a': 'b'});
            expect((await s.up.head('k'))!.metadata, {'a': 'b'});
            expect(await s.up.read('k'), [9, 9]);
          },
        ),
        (
          'delete',
          (s) async {
            await s.up.delete('k');
            expect(await s.up.exists('k'), isFalse);
          },
        ),
        (
          'deletePrefix',
          (s) async {
            await s.up.deletePrefix('k');
            expect(await s.up.exists('k'), isFalse);
          },
        ),
        (
          'copy',
          (s) async {
            await s.up.copy('k', 'd');
            expect(await s.up.read('d'), [9, 9]);
          },
        ),
      ];
      for (final (_, check) in checks) {
        final s = await _staleSetup();
        try {
          await check(s);
        } finally {
          await s.up.dispose();
        }
      }
    }, timeout: t(60));
  });

  group('the removal record of an encrypted old store', () {
    test('is recognised, and the next open removes its chunks', () async {
      final inner = InMemoryBackend();
      // The records of the old layout, each encrypted as 1.0.0 did it.
      final plain = InMemoryBackend();
      await writeOldTwoChunks(plain, 'k', 0);
      final encryptorFormat = testEncryptorFormat();
      for (final key in await keysOf(plain)) {
        final info = (await plain.head(key))!;
        await plantEncryptorFormat(
          inner,
          key,
          await plain.read(key),
          encryptorFormat: encryptorFormat,
          metadata: info.metadata,
          contentType: info.contentType,
        );
      }
      final old = encryptedOver(
        inner,
        encryption: testEncryption(encryptorFormat: encryptorFormat),
      );
      await old.replaceMetadata(
        'k__manifest',
        metadata: {'cellar.removed': '1'},
      );
      final current = InMemoryBackend();
      final up = ChunkedBackendUpgrade(oldStore: old, current: current);
      await chunkedBackendUpgradeDrained(up);
      expect(await up.exists('k'), isFalse);
      expect(
        (await keysOf(inner)).where((name) => name.startsWith('k')),
        isEmpty,
      );
      await up.dispose();
    }, timeout: t(30));
  });

  group('a streamed write onto an old key that is still filling', () {
    test(
      'lets delete, deletePrefix, write, replaceMetadata and head return',
      () async {
        final inner = InMemoryBackend();
        await writeOldTwoChunks(inner, 'k', 0);
        final current = GatedStore(InMemoryBackend())..refuseWrites = true;
        final up = ChunkedBackendUpgrade(oldStore: inner, current: current);
        await chunkedBackendUpgradeDrained(up);
        current.refuseWrites = false;
        final body = StreamController<List<int>>();
        final written = up.writeStream('k', body.stream);
        body.add([9]);
        await up.delete('k');
        await up.deletePrefix('k');
        await up.write('k', Uint8List.fromList([7]));
        await up.replaceMetadata('k', metadata: {'a': 'b'});
        await up.head('k');
        body.add([8]);
        await body.close();
        await written;
        expect(await up.read('k'), [9, 8]);
        await up.dispose();
      },
      timeout: t(30),
    );
  });

  group('a streamed write whose move could not land', () {
    test(
      'with an ifMatch fails once the object moves, and keeps the old bytes',
      () async {
        final inner = InMemoryBackend();
        await writeOldTwoChunks(inner, 'k', 0);
        final current = GatedStore(InMemoryBackend())..refuseWrites = true;
        final up = ChunkedBackendUpgrade(oldStore: inner, current: current);
        await chunkedBackendUpgradeDrained(up);
        final etag = (await up.head('k'))!.etag!;
        current
          ..refuseWrites = false
          ..refusedWrites = 1;
        final body = StreamController<List<int>>();
        final written = up.writeStream(
          'k',
          body.stream,
          WriteOptions(ifMatch: etag),
        );
        await up.replaceMetadata('k', metadata: {'a': 'b'});
        body.add([8]);
        await body.close();
        await expectLater(
          written,
          throwsA(
            isA<PreconditionFailedError>().having(
              (e) => e.expected,
              'expected',
              etag,
            ),
          ),
        );
        expect(await up.read('k'), [1, 2, 3, 4]);
        expect((await up.head('k'))!.metadata, {'a': 'b'});
        await up.dispose();
      },
      timeout: t(30),
    );

    test(
      'of one damaged key, two at once: the later commit wins whole',
      () async {
        final inner = InMemoryBackend();
        await writeOldTwoChunks(inner, 'k', 0);
        final current = GatedStore(InMemoryBackend())..refuseWrites = true;
        final up = ChunkedBackendUpgrade(oldStore: inner, current: current);
        await chunkedBackendUpgradeDrained(up);
        current
          ..refuseWrites = false
          ..refusedWrites = 2;
        final first = StreamController<List<int>>();
        final second = StreamController<List<int>>();
        final a = up.writeStream('k', first.stream);
        final b = up.writeStream('k', second.stream);
        first.add([1]);
        second.add([2]);
        await first.close();
        await a;
        await second.close();
        await b;
        expect(await up.read('k'), [2]);
        await up.dispose();
        expect(await keysOf(inner), isEmpty);
      },
      timeout: t(30),
    );
  });

  group('an etag of an old object', () {
    test('changes with each generation, at one time', () async {
      final inner = InMemoryBackend();
      await writeOldTwoChunks(inner, 'a__g0__c0', 0);
      final store = FixedTimeStore(inner, DateTime.utc(2026));
      final up = ChunkedBackendUpgrade(oldStore: store, current: store);
      await chunkedBackendUpgradeDrained(up);
      final first = (await up.head('a__g0__c0'))!.etag;
      await up.write('a__g0__c0', Uint8List.fromList([9]));
      await expectLater(
        up.write(
          'a__g0__c0',
          Uint8List.fromList([8]),
          WriteOptions(ifMatch: first),
        ),
        throwsA(isA<PreconditionFailedError>()),
      );
      expect(await up.read('a__g0__c0'), [9]);
      await up.dispose();
    }, timeout: t(30));
  });

  test(
    'the same-key conformance passes on a chunk stack whose object is old',
    () async {
      final report = await SameKeyConformance(
        create: (_) async {
          final held = Completer<void>();
          final old = WalkingStore(WalkCount());
          await writeOldTwoChunks(old, 'photos/one', 0);
          final current = InMemoryBackend();
          final up = runZoned(
            () => ChunkedBackendUpgrade(oldStore: old, current: current),
            zoneValues: {walkGateKey: held.future},
          );
          return SameKeyStack(
            backend: up,
            checkResidue: null,
            dispose: () async {
              if (!held.isCompleted) held.complete();
              await up.dispose();
              await old.dispose();
              await current.dispose();
            },
          );
        },
        serializesStreams: false,
        reportsProgress: false,
      ).run();
      expect([
        for (final f in report.failures) '${f.name}: ${f.detail}',
      ], isEmpty);
    },
    timeout: t(60),
  );
}
