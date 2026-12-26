import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart';
import 'package:cellar/src/backends/part_store/format/part_store_format.dart'
    show
        decodePartStoreFormatMark,
        encodePartStoreFormatMark,
        partStoreFormatMarkKey;
import 'package:cellar/src/backends/part_store/part_store_backend.dart'
    show partStoreFormatMarkKey, partStoreSettled;
import 'package:cellar/src/foundation/event_loop/event_loop.dart';
import 'package:cellar/testing.dart' show MemoryPartStore;
import 'package:test/test.dart';

import '../harness/failing_part_store.dart';
import '../harness/hold.dart';
import '../harness/step_log.dart';
import '../harness/test_encryption.dart';
import '../harness/timeouts.dart';
import '../harness/forwarding_part_store.dart';

const _partSize = 64;
const _limit = 64 * 1024;

Uint8List seq(int n, [int salt = 0]) =>
    Uint8List.fromList(List.generate(n, (i) => (i + salt) % 251));

/// A [PartStore] that counts the calls that change the store, and forwards
/// every call to [_inner].
final class _CountingPartStore implements PartStore {
  _CountingPartStore(this._inner);

  final PartStore _inner;

  /// The calls that would change a record or a part so far.
  int changes = 0;

  @override
  int get maxValueBytes => _inner.maxValueBytes;

  @override
  PartStoreCapabilities get capabilities => _inner.capabilities;

  @override
  Future<PartRecord?> readRecord(String key) => _inner.readRecord(key);

  @override
  Future<String?> writeRecord(
    String key,
    Uint8List value, {
    String? ifMatch,
    bool ifAbsent = false,
  }) {
    changes++;
    return _inner.writeRecord(key, value, ifMatch: ifMatch, ifAbsent: ifAbsent);
  }

  @override
  Future<void> deleteRecord(String key, {String? ifMatch}) {
    changes++;
    return _inner.deleteRecord(key, ifMatch: ifMatch);
  }

  @override
  Future<PartKeyPage> listRecords(
    String prefix, {
    String? cursor,
    required int limit,
  }) => _inner.listRecords(prefix, cursor: cursor, limit: limit);

  @override
  Future<void> putPart(String generation, int index, Uint8List bytes) {
    changes++;
    return _inner.putPart(generation, index, bytes);
  }

  @override
  Future<Uint8List?> readPart(
    String generation,
    int index, {
    int start = 0,
    int? length,
  }) => _inner.readPart(generation, index, start: start, length: length);

  @override
  Future<void> deleteParts(String generation) {
    changes++;
    return _inner.deleteParts(generation);
  }

  @override
  Future<PartKeyPage> listGenerations({String? cursor, required int limit}) =>
      _inner.listGenerations(cursor: cursor, limit: limit);
}

/// Every record and every part of [store], as bytes.
Future<Map<String, Object?>> _partStoreImage(ForwardingPartStore store) async {
  final image = <String, Object?>{};
  for (final key in store.recordKeys) {
    final record = (await store.readRecord(key))!;
    image['record $key'] = (
      etag: record.etag,
      value: base64Encode(record.value),
    );
  }
  for (final generation in store.partGenerations) {
    for (final index in store.partIndices(generation)) {
      final bytes = (await store.readPart(generation, index))!;
      image['part $generation/$index'] = base64Encode(bytes);
    }
  }
  return image;
}

/// A [ForwardingPartStore] that can fail a chosen mutation, to prove the engine
/// leaves every object whole and the sweep cleans up after a crash at any
/// step.
final class _FaultyPartStore extends ForwardingPartStore {
  _FaultyPartStore() : super.memory(maxValueBytes: _limit);

  int? failAt;
  int mutations = 0;
  bool failed = false;

  void _tick() {
    mutations++;
    if (failAt != null && mutations == failAt && !failed) {
      failed = true;
      throw const WriteError('injected', cause: 'a fault at this step');
    }
  }

  @override
  Future<void> putPart(String generation, int index, Uint8List bytes) {
    _tick();
    return super.putPart(generation, index, bytes);
  }

  @override
  Future<String?> writeRecord(
    String key,
    Uint8List value, {
    String? ifMatch,
    bool ifAbsent = false,
  }) {
    _tick();
    return super.writeRecord(key, value, ifMatch: ifMatch, ifAbsent: ifAbsent);
  }

  @override
  Future<void> deleteRecord(String key, {String? ifMatch}) {
    _tick();
    return super.deleteRecord(key, ifMatch: ifMatch);
  }

  @override
  Future<void> deleteParts(String generation) {
    _tick();
    return super.deleteParts(generation);
  }
}

/// A store whose holds are absent or can be held at part index 1.
final class _ReadHoldStore extends ForwardingPartStore {
  _ReadHoldStore(this.withHolds) : super.memory(maxValueBytes: _limit);

  final bool withHolds;
  Hold? hold;
  bool held = false;

  @override
  PartStoreCapabilities get capabilities => PartStoreCapabilities(
    conditions: super.capabilities.conditions,
    holds: withHolds ? memory : null,
  );

  @override
  Future<Uint8List?> readPart(
    String generation,
    int index, {
    int start = 0,
    int? length,
  }) async {
    if (hold != null && index == 1 && !held) {
      held = true;
      await hold!.arrive();
    }
    return super.readPart(generation, index, start: start, length: length);
  }
}

/// A [ForwardingPartStore] that holds a record write and a generation listing so
/// a sweep's snapshot can be taken between a writer's part put and its commit.
final class _SnapshotRaceStore extends ForwardingPartStore {
  _SnapshotRaceStore() : super.memory(maxValueBytes: _limit);

  Hold? commitHold;
  Hold? listHold;

  @override
  Future<String?> writeRecord(
    String key,
    Uint8List value, {
    String? ifMatch,
    bool ifAbsent = false,
  }) async {
    if (key == 'k' && commitHold != null) await commitHold!.arrive();
    return super.writeRecord(key, value, ifMatch: ifMatch, ifAbsent: ifAbsent);
  }

  @override
  Future<PartKeyPage> listGenerations({
    String? cursor,
    required int limit,
  }) async {
    if (listHold != null) await listHold!.arrive();
    return super.listGenerations(cursor: cursor, limit: limit);
  }
}

/// A [ForwardingPartStore] that holds a read and a cleanup's first part delete,
/// and counts calls that arrive after the backend is closed.
final class _SelfCleanupProbe extends ForwardingPartStore {
  _SelfCleanupProbe() : super.memory(maxValueBytes: _limit);

  final Hold readGate = Hold();
  final Hold deleteGate = Hold();
  bool gateRead = false;
  bool gateDelete = false;
  bool closed = false;
  final List<String> callsAfterClose = [];

  void _note(String call) {
    if (closed) callsAfterClose.add(call);
  }

  @override
  Future<Uint8List?> readPart(
    String generation,
    int index, {
    int start = 0,
    int? length,
  }) async {
    _note('readPart $index');
    if (gateRead && index == 0) {
      gateRead = false;
      await readGate.arrive();
    }
    return super.readPart(generation, index, start: start, length: length);
  }

  @override
  Future<void> deleteParts(String generation) async {
    _note('deleteParts');
    if (gateDelete) {
      gateDelete = false;
      await deleteGate.arrive();
    }
    return super.deleteParts(generation);
  }
}

/// A [ForwardingPartStore] that counts record writes made with no condition.
final class _CountingStore extends ForwardingPartStore {
  _CountingStore() : super.memory(maxValueBytes: _limit);

  int unconditionalWrites = 0;

  @override
  Future<String?> writeRecord(
    String key,
    Uint8List value, {
    String? ifMatch,
    bool ifAbsent = false,
  }) {
    if (ifMatch == null && !ifAbsent) unconditionalWrites++;
    return super.writeRecord(key, value, ifMatch: ifMatch, ifAbsent: ifAbsent);
  }
}

/// A source of random numbers that answers the numbers it was given, in order.
final class _ScriptedRandom implements Random {
  _ScriptedRandom(Iterable<int> values) : _values = ListQueue.of(values);

  final ListQueue<int> _values;

  @override
  int nextInt(int max) => _values.removeFirst();

  @override
  bool nextBool() => throw UnimplementedError();

  @override
  double nextDouble() => throw UnimplementedError();
}

/// A store whose next record write or delete can run a hook first, as another
/// instance writing just before this call lands does.
final class _HookStore extends ForwardingPartStore {
  _HookStore() : super.memory(maxValueBytes: _limit);

  Future<void> Function()? onWriteRecord;
  Future<void> Function()? onDeleteRecord;

  @override
  Future<String?> writeRecord(
    String key,
    Uint8List value, {
    String? ifMatch,
    bool ifAbsent = false,
  }) async {
    final hook = onWriteRecord;
    onWriteRecord = null;
    if (hook != null) await hook();
    return super.writeRecord(key, value, ifMatch: ifMatch, ifAbsent: ifAbsent);
  }

  @override
  Future<void> deleteRecord(String key, {String? ifMatch}) async {
    final hook = onDeleteRecord;
    onDeleteRecord = null;
    if (hook != null) await hook();
    return super.deleteRecord(key, ifMatch: ifMatch);
  }
}

/// A store whose [failAtDelete]th record delete fails as a store error.
final class _FailDeleteStore extends ForwardingPartStore {
  _FailDeleteStore() : super.memory(maxValueBytes: _limit);

  int failAtDelete = 0;
  int deletes = 0;

  @override
  Future<void> deleteRecord(String key, {String? ifMatch}) async {
    if (failAtDelete > 0 && ++deletes == failAtDelete) {
      throw const WriteError('injected', cause: 'delete failed');
    }
    return super.deleteRecord(key, ifMatch: ifMatch);
  }
}

/// A store that holds the first delete of part 0 of [generation].
final class _HoldSweepStore extends ForwardingPartStore {
  _HoldSweepStore(this.generation) : super.memory(maxValueBytes: _limit);

  final String generation;
  final Hold hold = Hold();
  bool held = false;

  @override
  Future<void> deleteParts(String generation) async {
    if (generation == this.generation && !held) {
      held = true;
      await hold.arrive();
    }
    return super.deleteParts(generation);
  }
}

/// A store in which another writer replaces the object `k` before every read of
/// its record.
final class _ReplacedAtEveryLook extends ForwardingPartStore {
  _ReplacedAtEveryLook() : super.memory();

  Future<void> Function()? replace;
  bool _replacing = false;

  @override
  Future<PartRecord?> readRecord(String key) async {
    final run = replace;
    if (run != null && !_replacing && key == 'k') {
      _replacing = true;
      await run();
      _replacing = false;
    }
    return super.readRecord(key);
  }
}

/// A store that throws a failed condition on every conditional write of `k`
/// once [refuse] is set.
final class _AlwaysRefuseStore extends ForwardingPartStore {
  _AlwaysRefuseStore() : super.memory(maxValueBytes: _limit);

  bool refuse = false;
  int refused = 0;

  @override
  Future<String?> writeRecord(
    String key,
    Uint8List value, {
    String? ifMatch,
    bool ifAbsent = false,
  }) {
    if (refuse && key == 'k' && (ifMatch != null || ifAbsent)) {
      refused++;
      throw PreconditionFailedError(key, expected: ifMatch);
    }
    return super.writeRecord(key, value, ifMatch: ifMatch, ifAbsent: ifAbsent);
  }
}

/// A store that fails one chosen kind of call with an error naming a key the
/// caller never used, as a backing's own row or record error does.
final class _FaultingCallStore extends ForwardingPartStore {
  _FaultingCallStore() : super.memory(maxValueBytes: _limit);

  String? failOn;

  static const _row = 'store-row-7';

  @override
  Future<PartRecord?> readRecord(String key) {
    if (failOn == 'readRecord') {
      throw const ReadError(_row, cause: 'injected');
    }
    return super.readRecord(key);
  }

  @override
  Future<String?> writeRecord(
    String key,
    Uint8List value, {
    String? ifMatch,
    bool ifAbsent = false,
  }) {
    if (failOn == 'writeRecord') {
      throw const WriteError(_row, cause: 'injected');
    }
    return super.writeRecord(key, value, ifMatch: ifMatch, ifAbsent: ifAbsent);
  }

  @override
  Future<void> deleteRecord(String key, {String? ifMatch}) {
    if (failOn == 'deleteRecord') {
      throw const WriteError(_row, cause: 'injected');
    }
    return super.deleteRecord(key, ifMatch: ifMatch);
  }

  @override
  Future<PartKeyPage> listRecords(
    String prefix, {
    String? cursor,
    required int limit,
  }) {
    if (failOn == 'listRecords') {
      throw const ReadError(_row, cause: 'injected');
    }
    return super.listRecords(prefix, cursor: cursor, limit: limit);
  }

  @override
  Future<void> putPart(String generation, int index, Uint8List bytes) {
    if (failOn == 'putPart') {
      throw const WriteError(_row, cause: 'injected');
    }
    return super.putPart(generation, index, bytes);
  }

  @override
  Future<Uint8List?> readPart(
    String generation,
    int index, {
    int start = 0,
    int? length,
  }) {
    if (failOn == 'readPart') {
      throw const ReadError(_row, cause: 'injected');
    }
    return super.readPart(generation, index, start: start, length: length);
  }
}

/// The generations of parts that hold at least one part, after a sweep must
/// be exactly the generations the store's records name.
Future<void> _expectNoOrphanParts(ForwardingPartStore store) async {
  final named = <String>{};
  for (final key in store.recordKeys) {
    if (key == partStoreFormatMarkKey) continue;
    final record = await store.readRecord(key);
    if (record == null) continue;
    final raw = (jsonDecode(utf8.decode(record.value)) as Map)
        .cast<String, Object?>();
    named.add(raw['generation']! as String);
  }
  expect(store.partGenerations.difference(named), isEmpty);
  for (final generation in named) {
    expect(store.partIndices(generation), isNotEmpty);
  }
}

/// The laws of the part-store kit (the "part-store kit" section of
/// ARCHITECTURE) and the engine's own basics. Runs on every platform.
void runPartStoreBattery() {
  group('PartStoreBackend', () {
    late ForwardingPartStore store;
    late PartStoreBackend backend;

    setUp(() {
      store = ForwardingPartStore.memory(maxValueBytes: _limit);
      backend = PartStoreBackend(store: store, partSize: _partSize);
    });

    tearDown(() => backend.dispose());

    test('round-trips bytes across boundary sizes', () async {
      for (final size in [0, 1, 63, 64, 65, 200, 4096]) {
        final data = seq(size, size);
        await backend.write('size-$size', data);
        expect(await backend.read('size-$size'), data, reason: 'size=$size');
        final streamed = <int>[];
        await for (final part in backend.readStream('size-$size')) {
          streamed.addAll(part);
        }
        expect(streamed, data, reason: 'streamed size=$size');
      }
    });

    test('writeStream produces the same object as write', () async {
      final data = seq(700, 5);
      await backend.writeStream('a', Stream.value(data));
      expect(await backend.read('a'), data);
    });

    test('readRange reads exact ranges across part boundaries', () async {
      final data = seq(200, 3);
      await backend.write('data', data);
      expect(
        await backend.readRange('data', start: 60, length: 72),
        data.sublist(60, 132),
      );
      expect(
        await backend.readRange('data', start: 180, length: 50),
        data.sublist(180, 200),
      );
      expect(await backend.readRange('data', start: 0, length: 0), isEmpty);
    });

    test('overwrite removes the replaced generation\'s parts and delete '
        'removes all of them', () async {
      await backend.write('a', seq(200, 1));
      expect(store.partCount, 4);
      await backend.write('a', seq(10, 2));
      expect(store.partCount, 1);
      await backend.writeStream('a', Stream.value(seq(200, 3)));
      expect(store.partCount, 4);
      await backend.delete('a');
      await partStoreSettled(backend);
      expect(store.partCount, 0);
      expect(await backend.exists('a'), isFalse);
    });

    test('deletePrefix removes every object under the prefix only', () async {
      await backend.write('photos/a', seq(100));
      await backend.write('photos/b', seq(100));
      await backend.write('docs/c', seq(100));
      await backend.deletePrefix('photos/');
      expect(await backend.walkKeys(), ['docs/c']);
      await partStoreSettled(backend);
      await _expectNoOrphanParts(store);
    });

    test('copy keeps the metadata and move copies no part and keeps the '
        'written time', () async {
      await backend.write(
        'from',
        seq(300, 4),
        const WriteOptions(contentType: 'c/t', metadata: {'m': '1'}),
      );
      store.restampRecord('from', DateTime.utc(2020, 1, 1));
      final written = (await backend.head('from'))!.lastModified;
      await backend.copy('from', 'copy');
      expect(await backend.read('copy'), seq(300, 4));
      expect((await backend.head('copy'))!.metadata, {'m': '1'});
      final puts = store.partPuts;
      await backend.capabilities.mover!.move('from', 'copy2');
      expect(store.partPuts, puts, reason: 'a move copies no part');
      expect(await backend.read('copy2'), seq(300, 4));
      expect((await backend.head('copy2'))!.lastModified, written);
      expect((await backend.head('copy2'))!.metadata, {'m': '1'});
      expect(await backend.exists('from'), isFalse);
    });

    Future<Map<String, Object?>> rawOf(String key) async =>
        (jsonDecode(utf8.decode((await store.readRecord(key))!.value)) as Map)
            .cast<String, Object?>();

    test(
      'a clear keeps the minor a later build wrote into the format mark',
      () async {
        await backend.write('a', seq(100));
        final mark = await store.readRecord(partStoreFormatMarkKey);
        await store.writeRecord(
          partStoreFormatMarkKey,
          Uint8List.fromList(
            utf8.encode(jsonEncode({'v': 1, 'born': 1, 'minor': 1})),
          ),
          ifMatch: mark?.etag,
        );

        await backend.capabilities.clearer!.clear();

        expect(
          (await store.readRecord(partStoreFormatMarkKey))!.value,
          isNotNull,
        );
        expect(
          (jsonDecode(
            utf8.decode(
              (await store.readRecord(partStoreFormatMarkKey))!.value,
            ),
          ) as Map)['minor'],
          1,
          reason: 'the clear lowered the minor',
        );
      },
    );

    Future<void> plant(String key, Map<String, Object?> fields) async {
      final record = await store.readRecord(key);
      final raw = (jsonDecode(
        utf8.decode(record!.value),
      ) as Map).cast<String, Object?>()..addAll(fields);
      await store.writeRecord(
        key,
        Uint8List.fromList(utf8.encode(jsonEncode(raw))),
        ifMatch: record.etag,
      );
    }

    test(
      'F3: an in-place change keeps the fields the engine does not know',
      () async {
        await backend.write(
          'a',
          seq(100),
          const WriteOptions(metadata: {'m': '1'}),
        );
        await plant('a', {'futureField': 'kept'});

        await backend.replaceMetadata('a', metadata: {'m': '2'});
        await backend.capabilities.ageStamps!.stamp(
          'a',
          agedFrom: DateTime.utc(2024),
          ifMatch: (await backend.head('a'))!.etag!,
        );

        expect((await rawOf('a'))['futureField'], 'kept');
        expect((await backend.head('a'))!.metadata, {'m': '2'});
      },
    );

    test('F3: a write over the key drops the field: a new object is born with '
        'none', () async {
      await backend.write('a', seq(100));
      await plant('a', {'futureField': 'kept'});

      await backend.write(
        'a',
        seq(80),
        const WriteOptions(metadata: {'m': '3'}),
      );

      expect((await rawOf('a')).containsKey('futureField'), isFalse);
    });

    test('F3: a copy starts with none, and the source keeps its own', () async {
      await backend.write('a', seq(100));
      await plant('a', {'futureField': 'kept'});

      await backend.copy('a', 'c');

      expect((await rawOf('c')).containsKey('futureField'), isFalse);
      expect((await rawOf('a'))['futureField'], 'kept');
    });

    test('F3: a copy onto a key that holds an object with another field has '
        'neither', () async {
      await backend.write('a', seq(100));
      await plant('a', {'futureField': 'kept'});
      await backend.write('c', seq(50));
      await plant('c', {'other': 2});

      await backend.copy('a', 'c');

      final copied = await rawOf('c');
      expect(copied.containsKey('futureField'), isFalse);
      expect(copied.containsKey('other'), isFalse);
    });

    test(
      'F3: a move carries the source\'s field and none of the destination\'s, '
      'onto a key that already holds an object',
      () async {
        await backend.write('a', seq(100));
        await plant('a', {'futureField': 'kept'});
        await backend.write('m', seq(50));
        await plant('m', {'other': 2});

        await backend.capabilities.mover!.move('a', 'm');

        final moved = await rawOf('m');
        expect(moved['futureField'], 'kept');
        expect(moved.containsKey('other'), isFalse);
        expect(await backend.exists('a'), isFalse);
      },
    );

    test('F4: a record carries the part size it was written with', () async {
      final small = ForwardingPartStore.memory(maxValueBytes: 64 * 1024);
      final writer = PartStoreBackend(store: small, partSize: 16);
      addTearDown(writer.dispose);
      final bytes = seq(100, 7);
      await writer.write('a', bytes, const WriteOptions(metadata: {'m': '1'}));
      Future<Map<String, Object?>> rawOf(String key) async =>
          (jsonDecode(utf8.decode((await small.readRecord(key))!.value)) as Map)
              .cast<String, Object?>();
      expect((await rawOf('a'))['partSize'], 16);
      expect((await rawOf('a'))['partCount'], 7);

      // Another engine with a larger part size reads the record by the size
      // the record names; a copy keeps it, and a new write uses its own.
      final reader = PartStoreBackend(store: small, partSize: 64);
      addTearDown(reader.dispose);
      expect(await reader.read('a'), bytes);
      await reader.copy('a', 'b');
      expect((await rawOf('b'))['partSize'], 16);
      expect(await reader.read('b'), bytes);
      await reader.write('c', bytes);
      expect((await rawOf('c'))['partSize'], 64);
      expect(await reader.read('c'), bytes);
    });

    test('age stamp changes neither the etag nor the written time', () async {
      await backend.write('a', seq(100));
      final before = (await backend.head('a'))!;
      final stamp = DateTime.utc(2024, 5, 6);
      await backend.capabilities.ageStamps!.stamp(
        'a',
        agedFrom: stamp,
        ifMatch: before.etag!,
      );
      final after = (await backend.head('a'))!;
      expect(after.etag, before.etag);
      expect(after.lastModified, before.lastModified);
      expect(after.agedFrom, stamp);
    });

    group('what a store of a given limit takes', () {
      PartStoreBackend over(int limit) {
        final small = PartStoreBackend(
          store: ForwardingPartStore.memory(maxValueBytes: limit),
        );
        addTearDown(small.dispose);
        return small;
      }

      for (final (limit, most) in [(1024, 473), (4096, 3545), (65536, 64985)]) {
        test('$limit bytes take one metadata entry of $most characters and no '
            'more', () async {
          final small = over(limit);
          WriteOptions entry(int length) =>
              WriteOptions(metadata: {'k': 'x' * length});
          await small.write('a', seq(10), entry(most));
          await expectLater(
            small.write('a', seq(10), entry(most + 1)),
            throwsA(isA<WriteError>()),
          );
        });
      }

      test('545 bytes are the least that take an object with no '
          'metadata', () async {
        await over(545).write('a', seq(10));
        for (final limit in [420, 544]) {
          await expectLater(
            over(limit).write('a', seq(10)),
            throwsA(isA<WriteError>()),
            reason: '$limit bytes',
          );
        }
      });

      // The room is kept for the longest seal entry, so the size of the object
      // changes nothing.
      test('809 bytes are the least that take an encrypted object, of one '
          'chunk or of several', () async {
        const least = 809;
        for (final size in [10, 100, 1000, 9000]) {
          for (final limit in [least, least - 1]) {
            final layer = encryptedOver(over(limit));
            addTearDown(layer.dispose);
            final write = layer.write('a', seq(size));
            if (limit == least) {
              await write;
            } else {
              await expectLater(
                write,
                throwsA(isA<WriteError>()),
                reason: '$size bytes at $limit',
              );
            }
          }
        }
      });
    });

    group('a record keeps room for an age stamp', () {
      const limit = 612;
      final stamp = DateTime.utc(2024, 5, 6);
      late ForwardingPartStore small;
      late PartStoreBackend tight;

      setUp(() {
        small = ForwardingPartStore.memory(maxValueBytes: limit);
        tight = PartStoreBackend(store: small);
        addTearDown(tight.dispose);
      });

      Map<String, String> metadata(int length) => {'m': 'x' * length};

      /// The longest metadata [accept] takes: one character more is a
      /// `WriteError`.
      Future<int> longest(Future<void> Function(int length) accept) async {
        for (var length = 1; length < limit; length++) {
          try {
            await accept(length);
          } on WriteError {
            return length - 1;
          }
        }
        fail('no metadata was refused');
      }

      Future<void> expectStamped(String key) async {
        final etag = (await tight.head(key))!.etag!;
        await tight.capabilities.ageStamps!.stamp(
          key,
          agedFrom: stamp,
          ifMatch: etag,
        );
        expect((await tight.head(key))!.agedFrom, stamp);
        expect(small.memory.largestValue, lessThanOrEqualTo(limit));
      }

      final body = seq(40000);
      final writes = <String, Future<void> Function(String key, int length)>{
        'write': (key, length) =>
            tight.write(key, body, WriteOptions(metadata: metadata(length))),
        'writeStream': (key, length) => tight.writeStream(
          key,
          Stream.value(body),
          WriteOptions(metadata: metadata(length)),
        ),
      };
      for (final MapEntry(key: name, value: write) in writes.entries) {
        test('a $name with no room for one is refused and stores nothing; one '
            'character less is written, and stamped', () async {
          final most = await longest((length) => write('probe', length));
          await tight.deletePrefix('');
          await expectLater(
            write('a', most + 1),
            throwsA(isA<WriteError>().having((e) => e.key, 'key', 'a')),
          );
          expect(await tight.exists('a'), isFalse);
          expect(small.memory.partCount, 0);
          await write('a', most);
          await expectStamped('a');
        });
      }

      test('a metadata change with no room for one is refused and changes '
          'nothing; one character less is made, and stamped', () async {
        await tight.write('a', body);
        final most = await longest(
          (length) => tight.replaceMetadata('a', metadata: metadata(length)),
        );
        expect((await tight.head('a'))!.metadata, metadata(most));
        await expectStamped('a');
      });

      test('the largest object is stamped, moved, stamped again and moved '
          'back', () async {
        await longest((length) => writes['write']!('a', length));
        await expectStamped('a');
        await tight.capabilities.mover!.move('a', 'b');
        await expectStamped('b');
        await tight.capabilities.mover!.move('b', 'a');
        await expectStamped('a');
      });

      test('the largest object of an instance with checksums is copied by one '
          'without, changed, stamped and moved', () async {
        final summing = PartStoreBackend(store: small, checksum: true);
        addTearDown(summing.dispose);
        final most = await longest(
          (length) => summing.write(
            'a',
            body,
            WriteOptions(metadata: metadata(length)),
          ),
        );
        final narrow = PartStoreBackend(store: small, partSize: 7);
        addTearDown(narrow.dispose);
        await narrow.copy('a', 'b');
        await narrow.replaceMetadata('b', metadata: metadata(most));
        expect((await tight.head('b'))!.metadata, metadata(most));
        await expectStamped('b');
        await narrow.capabilities.mover!.move('b', 'c');
        await expectStamped('c');
      });

      test(
        'a write that carries a stamp is refused before a part is put',
        () async {
          final most = await longest((length) => writes['write']!('a', length));
          await tight.deletePrefix('');
          final parts = small.memory.partPuts;
          for (final write in [
            (WriteOptions options) => tight.write('a', body, options),
            (WriteOptions options) =>
                tight.writeStream('a', Stream.value(body), options),
          ]) {
            await expectLater(
              write(
                WriteOptions(metadata: metadata(most + 1), agedFrom: stamp),
              ),
              throwsA(isA<WriteError>()),
            );
          }
          expect(small.memory.partPuts, parts);
          await tight.write(
            'a',
            body,
            WriteOptions(metadata: metadata(most), agedFrom: stamp),
          );
          expect((await tight.head('a'))!.agedFrom, stamp);
        },
      );

      test('the room kept for a later version is 256 bytes beyond every field '
          'this one writes', () async {
        final most = await longest((length) => writes['write']!('a', length));
        await expectStamped('a');
        await tight.capabilities.mover!.move('a', 'b');
        await expectStamped('b');
        final record = (await small.readRecord('b'))!;
        // The room of a checksum, which this instance does not write, is there
        // besides.
        expect(record.value.length + 256 + 19, lessThanOrEqualTo(limit));
        printOnFailure('$most characters of metadata at $limit bytes');
      });

      test('a copy of a record with no room for one is refused before a part '
          'is put', () async {
        await tight.write('a', body);
        final record = (await small.readRecord('a'))!;
        final known = (jsonDecode(utf8.decode(record.value)) as Map)
            .cast<String, Object?>();
        Uint8List of(int length) => Uint8List.fromList(
          utf8.encode(jsonEncode({...known, 'metadata': metadata(length)})),
        );
        await small.writeRecord('a', of(limit - of(0).length));
        final parts = small.memory.partPuts;
        await expectLater(tight.copy('a', 'b'), throwsA(isA<WriteError>()));
        expect(await tight.exists('b'), isFalse);
        expect(small.memory.partPuts, parts);
      });

      test('a stamp of a record that a later build filled is a WriteError and '
          'changes nothing', () async {
        await tight.write('a', body);
        final record = (await small.readRecord('a'))!;
        final known = (jsonDecode(utf8.decode(record.value)) as Map)
            .cast<String, Object?>();
        Uint8List of(int length) => Uint8List.fromList(
          utf8.encode(jsonEncode({...known, 'laterField': 'y' * length})),
        );
        await small.writeRecord('a', of(limit - of(0).length));
        final before = (await tight.head('a'))!;
        await expectLater(
          tight.capabilities.ageStamps!.stamp(
            'a',
            agedFrom: stamp,
            ifMatch: before.etag!,
          ),
          throwsA(isA<WriteError>().having((e) => e.key, 'key', 'a')),
        );
        final after = (await tight.head('a'))!;
        expect(after.agedFrom, isNull);
        expect(after.etag, before.etag);
        expect(small.memory.largestValue, lessThanOrEqualTo(limit));
      });
    });

    test('a restamped record reports its new written time at once', () async {
      await backend.write('a', seq(10));
      final when = DateTime.utc(2020, 1, 2, 3, 4, 5);
      store.restampRecord('a', when);
      expect((await backend.head('a'))!.lastModified, when);
      final listed = await backend.listPage('', limit: 5);
      expect(listed.entries.single.lastModified, when);
    });

    test(
      'checksum verify finds a changed part and noChecksum when absent',
      () async {
        final checked = PartStoreBackend(
          store: store,
          partSize: _partSize,
          checksum: true,
          verifyReads: true,
        );
        addTearDown(checked.dispose);
        await checked.write('a', seq(200));
        expect(
          await checked.capabilities.verifier!.verify('a'),
          VerifyOutcome.verified,
        );
        final record = await store.readRecord('a');
        final raw = (jsonDecode(utf8.decode(record!.value)) as Map)
            .cast<String, Object?>();
        store.flipPartByte(raw['generation']! as String, 1);
        await expectLater(
          checked.read('a'),
          throwsA(isA<CorruptedObjectError>()),
        );
        await expectLater(
          checked.capabilities.verifier!.verify('a'),
          throwsA(isA<CorruptedObjectError>()),
        );
        await backend.write('plain', seq(10));
        expect(
          await backend.capabilities.verifier!.verify('plain'),
          VerifyOutcome.noChecksum,
        );
      },
    );

    group('the format mark (ruling b)', () {
      test('is one reserved record holding a map with the version, never '
          'listed, and written on the first write', () async {
        await backend.write('a', seq(10));
        final raw = jsonDecode(
          utf8.decode((await store.readRecord(partStoreFormatMarkKey))!.value),
        );
        expect(raw, {'v': 1, 'born': 1, 'minor': 0});
        final listed = await backend.walkKeys();
        expect(listed, ['a']);
        expect(
          await backend.listPage('', limit: 10),
          isA<ListPage>().having(
            (p) => [for (final e in p.entries) e.key],
            'keys',
            ['a'],
          ),
        );
      });

      test('a mark without born reads as 1 and a rewrite keeps unknown '
          'fields', () {
        final decoded = decodePartStoreFormatMark(
          utf8.encode(jsonEncode({'v': 1, 'future': 'keep'})),
        );
        expect(decoded.born, 1);
        final rewritten = jsonDecode(
          utf8.decode(encodePartStoreFormatMark(existing: decoded)),
        );
        expect(rewritten, {'v': 1, 'born': 1, 'minor': 0, 'future': 'keep'});
        expect(jsonDecode(utf8.decode(encodePartStoreFormatMark(born: 1))), {
          'v': 1,
          'born': 1,
          'minor': 0,
        });
      });

      test(
        'a mark of a newer version refuses the store and changes nothing',
        () async {
          await backend.write('a', seq(10));
          final mark = await store.readRecord(partStoreFormatMarkKey);
          await store.writeRecord(
            partStoreFormatMarkKey,
            Uint8List.fromList(utf8.encode(jsonEncode({'v': 2}))),
            ifMatch: mark!.etag,
          );
          final before = await _partStoreImage(store);
          final operations =
              <String, Future<Object?> Function(PartStoreBackend)>{
                'write': (b) => b.write('b', seq(5)),
                'writeStream': (b) => b.writeStream('b', Stream.value(seq(5))),
                'read': (b) => b.read('a'),
                'readRange': (b) => b.readRange('a', start: 0, length: 4),
                'exists': (b) => b.exists('a'),
                'head': (b) => b.head('a'),
                'listPage': (b) => b.listPage('', limit: 10),
                'walkKeys': (b) => b.walkKeys(),
                'verify': (b) => b.capabilities.verifier!.verify('a'),
                'delete': (b) => b.delete('a'),
                'copy': (b) => b.copy('a', 'c'),
                'move': (b) => b.capabilities.mover!.move('a', 'c'),
                'replaceMetadata': (b) =>
                    b.replaceMetadata('a', metadata: {'k': 'v'}),
                'stamp': (b) => b.capabilities.ageStamps!.stamp(
                  'a',
                  agedFrom: DateTime.utc(2024, 5, 6),
                  ifMatch: 'x',
                ),
                'deletePrefix': (b) => b.deletePrefix(''),
                'clear': (b) => b.capabilities.clearer!.clear(),
              };
          for (final entry in operations.entries) {
            final counted = _CountingPartStore(store);
            final newer = PartStoreBackend(store: counted, partSize: _partSize);
            await expectLater(
              entry.value(newer),
              throwsA(isA<IncompatibleStoreError>()),
              reason: '${entry.key} was not refused',
            );
            expect(
              counted.changes,
              0,
              reason: '${entry.key} made a changing call before the refusal',
            );
            expect(
              await _partStoreImage(store),
              before,
              reason: '${entry.key} changed a record or a part',
            );
            await newer.dispose();
          }
        },
      );

      test('deletePrefix deletes objects and leaves the format mark alone; '
          'clear removes the records and keeps the mark', () async {
        await backend.write('a', seq(10));
        expect(await store.readRecord(partStoreFormatMarkKey), isNotNull);

        await backend.deletePrefix('');
        expect(await backend.exists('a'), isFalse);
        expect(await store.readRecord(partStoreFormatMarkKey), isNotNull);

        await backend.capabilities.clearer!.clear();
        // The mark is the one record a clear leaves: it keeps the store's minor.
        expect(store.recordKeys, [partStoreFormatMarkKey]);
        expect(store.partCount, 0);
        await backend.write('b', seq(4));
        expect(await backend.read('b'), seq(4));
      });
    });

    test(
      'law 2: metadata that cannot fit is refused before any part is put',
      () async {
        final small = ForwardingPartStore.memory(maxValueBytes: 592);
        final tight = PartStoreBackend(store: small, partSize: 64);
        addTearDown(tight.dispose);
        final puts = small.partPuts;
        final matcher = throwsA(
          isA<WriteError>().having(
            (e) => e.toString(),
            'message',
            allOf(contains('limit'), contains('592')),
          ),
        );
        await expectLater(
          tight.write('a', seq(10), WriteOptions(metadata: {'big': 'x' * 300})),
          matcher,
        );
        expect(small.partPuts, puts, reason: 'no part was put');
        expect(small.recordCount, 0);
        await expectLater(
          tight.writeStream(
            'b',
            Stream.value(seq(10)),
            WriteOptions(metadata: {'big': 'x' * 300}),
          ),
          matcher,
        );
        expect(small.partPuts, puts);
        expect(await tight.exists('b'), isFalse);
      },
    );

    test('law 3: the key space is the caller\'s', () async {
      final keys = ['a', 'a__manifest', 'a__g1__c2', 'a__gallery'];
      for (final key in keys) {
        await backend.write(key, seq(100, key.length));
      }
      expect(await backend.walkKeys(), keys..sort());
      for (final key in keys) {
        expect(await backend.read(key), seq(100, key.length));
      }
      await backend.delete('a');
      await partStoreSettled(backend);
      for (final key in keys.skip(1)) {
        expect(await backend.read(key), seq(100, key.length), reason: key);
      }
      expect(await backend.walkKeys(), keys.skip(1).toList()..sort());
    });

    test('law 5: a listing reads no part', () async {
      for (var i = 0; i < 8; i++) {
        await backend.write('k$i', seq(200, i));
      }
      final reads = store.partReads;
      final puts = store.partPuts;
      final listed = await backend.walkKeys();
      expect(listed, hasLength(8));
      final withInfo = await backend.listWithInfo();
      expect(withInfo, hasLength(8));
      expect(store.partReads, reads, reason: 'a walk reads no part');
      expect(store.partPuts, puts);
    });

    group('law 6: a crash at every step leaves each key whole', () {
      test('write and replace', () async {
        final old = seq(200, 1);
        final fresh = seq(130, 7);
        final clean = _FaultyPartStore();
        final cb = PartStoreBackend(store: clean, partSize: _partSize);
        await cb.write('k', old);
        clean.mutations = 0;
        await cb.write('k', fresh, const WriteOptions(metadata: {'m': '1'}));
        final total = clean.mutations;
        await cb.dispose();
        expect(total, greaterThan(0));
        for (var nth = 1; nth <= total; nth++) {
          final faulty = _FaultyPartStore();
          final b = PartStoreBackend(store: faulty, partSize: _partSize);
          await b.write('k', old);
          faulty.mutations = 0;
          faulty.failAt = nth;
          try {
            await b.write('k', fresh);
          } on StorageError {
            // The injected fault.
          }
          final reopened = PartStoreBackend(store: faulty, partSize: _partSize);
          expect(
            await reopened.read('k'),
            anyOf(equals(old), equals(fresh)),
            reason: 'fault $nth: k whole',
          );
          await reopened.capabilities.leftovers!.sweep();
          await _expectNoOrphanParts(faulty);
          await reopened.dispose();
          await b.dispose();
        }
      });

      test('delete', () async {
        final data = seq(150, 2);
        final clean = _FaultyPartStore();
        final cb = PartStoreBackend(store: clean, partSize: _partSize);
        await cb.write('k', data);
        clean.mutations = 0;
        await cb.delete('k');
        final total = clean.mutations;
        await cb.dispose();
        for (var nth = 1; nth <= total; nth++) {
          final faulty = _FaultyPartStore();
          final b = PartStoreBackend(store: faulty, partSize: _partSize);
          await b.write('k', data);
          faulty.mutations = 0;
          faulty.failAt = nth;
          try {
            await b.delete('k');
          } on StorageError {
            // The injected fault.
          }
          final reopened = PartStoreBackend(store: faulty, partSize: _partSize);
          if (await reopened.exists('k')) {
            expect(await reopened.read('k'), data, reason: 'fault $nth');
          }
          await reopened.capabilities.leftovers!.sweep();
          await _expectNoOrphanParts(faulty);
          await reopened.dispose();
          await b.dispose();
        }
      });

      test('move', () async {
        final data = seq(150, 3);
        final clean = _FaultyPartStore();
        final cb = PartStoreBackend(store: clean, partSize: _partSize);
        await cb.write('from', data);
        clean.mutations = 0;
        await cb.capabilities.mover!.move('from', 'to');
        final total = clean.mutations;
        await cb.dispose();
        expect(total, greaterThan(0));
        for (var nth = 1; nth <= total; nth++) {
          final faulty = _FaultyPartStore();
          final b = PartStoreBackend(store: faulty, partSize: _partSize);
          await b.write('from', data);
          faulty.mutations = 0;
          faulty.failAt = nth;
          try {
            await b.capabilities.mover!.move('from', 'to');
          } on StorageError {
            // The injected fault.
          }
          final reopened = PartStoreBackend(store: faulty, partSize: _partSize);
          final atFrom = await reopened.exists('from');
          final atTo = await reopened.exists('to');
          expect(atFrom || atTo, isTrue, reason: 'fault $nth');
          if (atTo) expect(await reopened.read('to'), data);
          if (atFrom) expect(await reopened.read('from'), data);
          await reopened.capabilities.leftovers!.sweep();
          await _expectNoOrphanParts(faulty);
          await reopened.dispose();
          await b.dispose();
        }
      });
    });

    test('law 7: one conditional write decides between two writers', () async {
      final shared = _CountingStore();
      final a = PartStoreBackend(store: shared, partSize: _partSize);
      final b = PartStoreBackend(store: shared, partSize: _partSize);
      addTearDown(a.dispose);
      addTearDown(b.dispose);
      final one = seq(300, 1);
      final two = seq(300, 2);
      await Future.wait([a.write('k', one), b.write('k', two)]);
      final got = await a.read('k');
      expect(got, anyOf(equals(one), equals(two)), reason: 'one whole object');
      expect(
        shared.unconditionalWrites,
        0,
        reason: 'every commit names the revision or absence it replaces',
      );
      await a.capabilities.leftovers!.sweep();
      await _expectNoOrphanParts(shared);
    });

    test('a store says what it can do in one value, and a hold of it is an '
        'object that ends once', () async {
      final holder = MemoryPartStore(conditions: false);
      expect(holder.capabilities.conditions, isFalse);
      expect(MemoryPartStore().capabilities.conditions, isTrue);
      final PartHolds holds = holder.capabilities.holds!;

      final PartHold first = await holds.holdShared('g');
      final PartHold second = await holds.holdShared('g');
      expect(await holds.tryHoldExclusive('g'), isNull);
      await first.release();
      await first.release();
      expect(
        await holds.tryHoldExclusive('g'),
        isNull,
        reason: 'the second release of one hold leaves the other hold alone',
      );
      await second.release();

      final PartHold? alone = await holds.tryHoldExclusive('g');
      expect(alone, isNotNull);
      expect(await holds.tryHoldExclusive('g'), isNull);
      final waiting = holds.holdShared('g');
      await alone!.release();
      final PartHold reader = await waiting;
      await alone.release();
      expect(await holds.tryHoldExclusive('g'), isNull);
      await reader.release();
      expect(await holds.tryHoldExclusive('g'), isNotNull);
    });

    test('law 8: a store with no conditional write answers conditions false '
        'and refuses conditional calls', () async {
      final plain = ForwardingPartStore.memory(
        maxValueBytes: _limit,
        conditions: false,
      );
      final b = PartStoreBackend(store: plain, partSize: _partSize);
      addTearDown(b.dispose);
      expect(b.capabilities.conditions, isFalse);
      expect(b.capabilities.ageStamps, isNull);
      await b.write('a', seq(10));
      expect((await b.head('a'))!.etag, isNull);
      expect(await b.read('a'), seq(10));
      for (final call in <Future<Object?> Function()>[
        () => b.write('b', seq(5), const WriteOptions(ifAbsent: true)),
        () => b.write('a', seq(5), const WriteOptions(ifMatch: 'x')),
        () => b.writeStream(
          'b',
          Stream.value(seq(5)),
          const WriteOptions(ifAbsent: true),
        ),
        () => b.delete('a', ifMatch: 'x'),
        () => b.replaceMetadata('a', metadata: {}, ifMatch: 'x'),
      ]) {
        await expectLater(
          call(),
          throwsA(
            isA<CapabilityMissingError>().having(
              (e) => e.capability,
              'capability',
              'conditions',
            ),
          ),
        );
      }
      expect(await b.read('a'), seq(10));
      expect(await b.exists('b'), isFalse);
    });

    group('law 9: a reader in another instance sees one whole object', () {
      for (final withHolds in [false, true]) {
        test(
          withHolds
              ? 'with holds: the old bytes, whole'
              : 'without holds: the old bytes whole or a clean error',
          () async {
            final shared = _ReadHoldStore(withHolds);
            final reader = PartStoreBackend(store: shared, partSize: _partSize);
            final writer = PartStoreBackend(store: shared, partSize: _partSize);
            addTearDown(reader.dispose);
            addTearDown(writer.dispose);
            final old = seq(300, 1);
            final fresh = seq(300, 2);
            await writer.write('k', old);
            final hold = Hold();
            shared.hold = hold;
            final pending = reader.read('k');
            await hold.reached.boundedStep(
              const Duration(seconds: 5),
              'the read reaches its held part',
            );
            await writer.write('k', fresh);
            hold.release();
            if (withHolds) {
              expect(await pending, old);
            } else {
              try {
                expect(await pending, anyOf(equals(old), equals(fresh)));
              } on ObjectNotFoundError {
                // The stated error when another instance replaced the object.
              }
            }
            await writer.capabilities.leftovers!.sweep();
            await partStoreSettled(writer);
            await partStoreSettled(reader);
            expect(await writer.read('k'), fresh);
            await _expectNoOrphanParts(shared);
          },
        );
      }
    });

    test('a sweep never removes a part of a generation a record names, '
        'whatever moment its snapshot was taken', () async {
      final racing = _SnapshotRaceStore();
      final writer = PartStoreBackend(store: racing, partSize: _partSize);
      final sweeper = PartStoreBackend(store: racing, partSize: _partSize);
      addTearDown(writer.dispose);
      addTearDown(sweeper.dispose);
      final commitHold = Hold();
      final listHold = Hold();
      racing.commitHold = commitHold;
      racing.listHold = listHold;
      final data = seq(200, 1);
      final writing = writer.write('k', data);
      await commitHold.reached.boundedStep(
        const Duration(seconds: 5),
        'the write reaches its record commit',
      );
      final sweeping = sweeper.capabilities.leftovers!.sweep();
      await listHold.reached.boundedStep(
        const Duration(seconds: 5),
        'the sweep lists its generations',
      );
      commitHold.release();
      await writing.boundedStep(
        const Duration(seconds: 5),
        'the write commits',
      );
      listHold.release();
      await sweeping.boundedStep(
        const Duration(seconds: 5),
        'the sweep finishes',
      );
      expect(await writer.read('k'), data);
    }, timeout: t(30));

    test('law 11: a sweep leaves no part that no record names', () async {
      for (var i = 0; i < 5; i++) {
        await backend.write('k$i', seq(100, i));
      }
      await backend.delete('k2');
      await partStoreSettled(backend);
      await store.putPart('orphan-generation', 0, seq(10, 9));
      expect(store.partGenerations, contains('orphan-generation'));
      final letGo = await store.tryHoldExclusive('held-generation');
      expect(letGo, isNotNull);
      await store.putPart('held-generation', 0, seq(10, 8));
      await backend.capabilities.leftovers!.sweep();
      expect(
        store.partGenerations,
        contains('held-generation'),
        reason: 'a generation a filler holds is left to it',
      );
      await letGo!.release();
      await backend.capabilities.leftovers!.sweep();
      await _expectNoOrphanParts(store);
    });

    test('a failed commit deletes the parts it put', () async {
      final failStore = _HookStore();
      final b = PartStoreBackend(store: failStore, partSize: _partSize);
      addTearDown(b.dispose);
      final old = seq(200, 1);
      await b.write('k', old);
      final oldParts = failStore.partCount;
      final oldGenerations = Set<String>.of(failStore.partGenerations);
      failStore.onWriteRecord = () async =>
          throw const WriteError('injected', cause: 'commit failed');
      await expectLater(b.write('k', seq(130, 2)), throwsA(isA<WriteError>()));
      expect(failStore.partCount, oldParts);
      expect(failStore.partGenerations, oldGenerations);
      expect(await b.read('k'), old);
      await b.write('k', seq(130, 2));
      expect(await b.read('k'), seq(130, 2));
    });

    test(
      'a missing part is a CorruptedObjectError naming the key and part',
      () async {
        await backend.write('k', seq(200, 1));
        final record = await store.readRecord('k');
        final raw = (jsonDecode(utf8.decode(record!.value)) as Map)
            .cast<String, Object?>();
        final holed = PartStoreBackend(
          store: HoledPartStore(
            store,
            generation: raw['generation']! as String,
            index: 1,
          ),
          partSize: _partSize,
        );
        addTearDown(holed.dispose);
        final error = throwsA(
          isA<CorruptedObjectError>()
              .having((e) => e.key, 'key', 'k')
              .having((e) => e.cause, 'cause', contains('Missing part 1')),
        );
        await expectLater(holed.read('k'), error);
        await expectLater(
          holed.readStream('k').toList(),
          throwsA(isA<CorruptedObjectError>().having((e) => e.key, 'key', 'k')),
        );
        await expectLater(
          holed.readRange('k', start: 70, length: 10),
          throwsA(isA<CorruptedObjectError>().having((e) => e.key, 'key', 'k')),
        );
      },
    );

    test('a conditional write, an ifAbsent write and a delete that lose the '
        'race name both etags and put nothing', () async {
      final shared = _HookStore();
      final a = PartStoreBackend(store: shared, partSize: _partSize);
      final b = PartStoreBackend(store: shared, partSize: _partSize);
      addTearDown(a.dispose);
      addTearDown(b.dispose);
      final old = seq(200, 1);
      final fresh = seq(70, 3);
      await a.write('k', old);
      final etag = (await a.head('k'))!.etag;
      final putsBefore = shared.partPuts;

      shared.onWriteRecord = () => b.write('k', fresh);
      Object? error;
      try {
        await a.write('k', seq(130, 2), WriteOptions(ifMatch: etag));
      } on Object catch (e) {
        error = e;
      }
      expect(error, isA<PreconditionFailedError>());
      final theirs = (await b.head('k'))!.etag;
      expect((error! as PreconditionFailedError).key, 'k');
      expect((error as PreconditionFailedError).expected, etag);
      expect(error.actual, theirs);
      expect(await b.read('k'), fresh);
      expect(
        shared.partPuts - putsBefore,
        3 + 2,
        reason: 'every part is put once; a lost round re-commits only',
      );
      await a.capabilities.leftovers!.sweep();
      await partStoreSettled(a);
      await partStoreSettled(b);
      await _expectNoOrphanParts(shared);

      shared.onWriteRecord = () => b.write('j', fresh);
      Object? absentError;
      try {
        await a.write('j', seq(130, 2), const WriteOptions(ifAbsent: true));
      } on Object catch (e) {
        absentError = e;
      }
      expect(absentError, isA<PreconditionFailedError>());
      final absent = absentError! as PreconditionFailedError;
      final jEtag = (await b.head('j'))!.etag;
      expect(absent.expected, isNull);
      expect(absent.actual, jEtag);
      expect(await b.read('j'), fresh);

      await a.write('d', old);
      final dEtag = (await a.head('d'))!.etag;
      shared.onDeleteRecord = () => b.write('d', fresh);
      Object? deleteError;
      try {
        await a.delete('d', ifMatch: dEtag);
      } on Object catch (e) {
        deleteError = e;
      }
      expect(deleteError, isA<PreconditionFailedError>());
      final deleted = deleteError! as PreconditionFailedError;
      expect(deleted.expected, dEtag);
      expect(deleted.actual, (await b.head('d'))!.etag);
      expect(await b.read('d'), fresh);
      await partStoreSettled(a);
      await partStoreSettled(b);
      await _expectNoOrphanParts(shared);
    });

    test('a metadata change that loses a round keeps the newer record\'s '
        'generation and applies its metadata', () async {
      final shared = _HookStore();
      final a = PartStoreBackend(store: shared, partSize: _partSize);
      final b = PartStoreBackend(store: shared, partSize: _partSize);
      addTearDown(a.dispose);
      addTearDown(b.dispose);
      await a.write(
        'k',
        seq(200, 1),
        const WriteOptions(metadata: {'m': 'old'}),
      );
      final fresh = seq(70, 2);
      String? generationAfterWrite;
      shared.onWriteRecord = () async {
        await b.write('k', fresh, const WriteOptions(metadata: {'from': 'b'}));
        final record = await shared.readRecord('k');
        final raw = (jsonDecode(utf8.decode(record!.value)) as Map)
            .cast<String, Object?>();
        generationAfterWrite = raw['generation']! as String;
      };
      await a.replaceMetadata('k', metadata: {'m': 'new'});
      expect(generationAfterWrite, isNotNull);
      final record = await shared.readRecord('k');
      final raw = (jsonDecode(utf8.decode(record!.value)) as Map)
          .cast<String, Object?>();
      expect(raw['generation'], generationAfterWrite);
      expect(await a.read('k'), fresh);
      expect((await a.head('k'))!.metadata, {'m': 'new'});
      await partStoreSettled(a);
      await partStoreSettled(b);
      await _expectNoOrphanParts(shared);
    });

    test('a deletePrefix that fails midway leaves every listed key whole and '
        'a retry clears', () async {
      final failStore = _FailDeleteStore();
      final b = PartStoreBackend(store: failStore, partSize: _partSize);
      addTearDown(b.dispose);
      final data = {for (var i = 0; i < 5; i++) 'p$i': seq(100, i)};
      for (final entry in data.entries) {
        await b.write(entry.key, entry.value);
      }
      failStore.failAtDelete = 3;
      await expectLater(b.deletePrefix('p'), throwsA(isA<WriteError>()));
      final listed = await b.walkKeys();
      expect(listed, isNotEmpty);
      expect(listed.length, lessThan(5));
      for (final key in listed) {
        expect(await b.read(key), data[key], reason: key);
      }
      failStore.failAtDelete = 0;
      await b.deletePrefix('p');
      expect(await b.walkKeys(), isEmpty);
      await partStoreSettled(b);
      await b.capabilities.leftovers!.sweep();
      await _expectNoOrphanParts(failStore);
    });

    test('law 9: a reader in another instance sees one whole object when the '
        'other deletes it', () async {
      for (final withHolds in [false, true]) {
        final shared = _ReadHoldStore(withHolds);
        final reader = PartStoreBackend(store: shared, partSize: _partSize);
        final writer = PartStoreBackend(store: shared, partSize: _partSize);
        addTearDown(reader.dispose);
        addTearDown(writer.dispose);
        final old = seq(300, 1);
        await writer.write('k', old);
        final hold = Hold();
        shared.hold = hold;
        final pending = reader.read('k');
        await hold.reached.boundedStep(
          const Duration(seconds: 5),
          'the read reaches its held part',
        );
        await writer.delete('k');
        hold.release();
        if (withHolds) {
          expect(await pending, old);
        } else {
          try {
            expect(await pending, old);
          } on ObjectNotFoundError {
            // The stated error when another instance deleted the object.
          }
        }
        await writer.capabilities.leftovers!.sweep();
        await partStoreSettled(writer);
        await partStoreSettled(reader);
        expect(await writer.exists('k'), isFalse);
        await _expectNoOrphanParts(shared);
      }
    });

    test('law 12: the engine draws a generation no filler holds, and fails '
        'after eight', () async {
      final drawStore = _HookStore();
      final b = PartStoreBackend(store: drawStore, partSize: _partSize);
      addTearDown(b.dispose);
      final saved = PartStoreBackend.random;
      addTearDown(() => PartStoreBackend.random = saved);
      const fixedMs = 0x0123456789ab;
      final savedTime = PartStoreBackend.generationTime;
      addTearDown(() => PartStoreBackend.generationTime = savedTime);
      PartStoreBackend.generationTime = () =>
          DateTime.fromMillisecondsSinceEpoch(fixedMs, isUtc: true);
      String token(int first) =>
          '${fixedMs.toRadixString(16).padLeft(12, '0')}'
          '${first.toRadixString(16).padLeft(2, '0')}${'0' * 18}';
      List<int> draw(int first) => [first, for (var i = 1; i < 10; i++) 0];
      final letGo = await drawStore.tryHoldExclusive(token(0));
      expect(letGo, isNotNull);
      PartStoreBackend.random = _ScriptedRandom([
        ...draw(0), // the held generation
        ...draw(1), // the free one it draws next
        0, 0, 0, // the new record's revision
      ]);
      await b.writeStream('k', Stream.value(seq(100, 1)));
      final record = await drawStore.readRecord('k');
      final raw = (jsonDecode(utf8.decode(record!.value)) as Map)
          .cast<String, Object?>();
      expect(raw['generation'], token(1));
      expect(await b.read('k'), seq(100, 1));
      await letGo!.release();

      final holds = <PartHold>[];
      for (var i = 0; i < 8; i++) {
        final hold = await drawStore.tryHoldExclusive(token(i));
        expect(hold, isNotNull);
        holds.add(hold!);
      }
      PartStoreBackend.random = _ScriptedRandom([
        for (var i = 0; i < 8; i++) ...draw(i),
      ]);
      await expectLater(
        b.writeStream('j', Stream.value(seq(10, 2))),
        throwsA(
          isA<WriteError>().having(
            (e) => e.cause,
            'cause',
            contains('no free generation'),
          ),
        ),
      );
      expect(await b.exists('j'), isFalse);
      expect(drawStore.partGenerations.where((g) => g != token(1)), isEmpty);
      for (final hold in holds) {
        await hold.release();
      }
    });

    test('dispose waits for the background cleanup it started', () async {
      final probe = _SelfCleanupProbe();
      final backend = PartStoreBackend(store: probe, partSize: _partSize);
      addTearDown(backend.dispose);
      await backend.write('k', seq(_partSize + 36, 1));
      probe.gateRead = true;
      final reading = backend.read('k');
      await probe.readGate.reached.boundedStep(
        const Duration(seconds: 5),
        'the read is held',
      );
      await backend.write('k', seq(_partSize + 20, 2));
      probe.gateDelete = true;
      probe.readGate.release();
      await reading.boundedStep(const Duration(seconds: 5), 'the read ends');
      await probe.deleteGate.reached.boundedStep(
        const Duration(seconds: 5),
        'the background cleanup reaches its delete',
      );
      var disposed = false;
      final disposing = backend.dispose().then((_) => disposed = true);
      await eventLoopTurn();
      expect(
        disposed,
        isFalse,
        reason: 'dispose waits for the cleanup it started',
      );
      probe.deleteGate.release();
      await disposing.boundedStep(const Duration(seconds: 5), 'dispose ends');
      probe.closed = true;
      expect(probe.callsAfterClose, isEmpty);
    }, timeout: t(30));

    test('dispose waits for the sweep page in flight and stops before the '
        'next one', () async {
      final sweepStore = _HoldSweepStore('orphan-a');
      final b = PartStoreBackend(store: sweepStore, partSize: _partSize);
      await b.write('k', seq(100, 1));
      await partStoreSettled(b);
      await sweepStore.putPart('orphan-a', 0, seq(10, 1));
      await sweepStore.putPart('orphan-z', 0, seq(10, 2));
      final sweeping = b.capabilities.leftovers!.sweep();
      await sweepStore.hold.reached.boundedStep(
        const Duration(seconds: 5),
        'the sweep reaches its held delete',
      );
      var disposed = false;
      final disposing = b.dispose().then((_) => disposed = true);
      await eventLoopTurn();
      expect(disposed, isFalse, reason: 'dispose waits for the page in flight');
      sweepStore.hold.release();
      await disposing.boundedStep(
        const Duration(seconds: 5),
        'the dispose finishes',
      );
      await sweeping.boundedStep(
        const Duration(seconds: 5),
        'the sweep finishes',
      );
      expect(sweepStore.partGenerations, isNot(contains('orphan-a')));
      expect(
        sweepStore.partGenerations,
        contains('orphan-z'),
        reason: 'the next page waits for the next sweep',
      );
    });

    test('a reader that arrives while a commit holds the record reads the '
        'old object whole, then the new one', () async {
      final shared = _HookStore();
      final writer = PartStoreBackend(store: shared, partSize: _partSize);
      final reader = PartStoreBackend(store: shared, partSize: _partSize);
      addTearDown(writer.dispose);
      addTearDown(reader.dispose);
      final old = seq(200, 1);
      final fresh = seq(130, 2);
      await writer.write('k', old);
      Uint8List? during;
      shared.onWriteRecord = () async {
        during = await reader.read('k');
      };
      await writer.write('k', fresh);
      expect(during, old, reason: 'the old object whole during the commit');
      expect(await reader.read('k'), fresh);
      await writer.capabilities.leftovers!.sweep();
      await partStoreSettled(writer);
      await partStoreSettled(reader);
      await _expectNoOrphanParts(shared);
    });

    test('an error names the caller\'s key through every part put of write '
        'and writeStream', () async {
      for (final streamed in [false, true]) {
        final failStore = _FaultingCallStore();
        final b = PartStoreBackend(store: failStore, partSize: _partSize);
        addTearDown(b.dispose);
        await b.write('dir/k', seq(200, 1));
        final old = await b.read('dir/k');
        failStore.failOn = 'putPart';
        final matcher = throwsA(
          isA<WriteError>().having((e) => e.key, 'key', 'dir/k'),
        );
        if (streamed) {
          await expectLater(
            b.writeStream('dir/k', Stream.value(seq(130, 2))),
            matcher,
          );
        } else {
          await expectLater(b.write('dir/k', seq(130, 2)), matcher);
        }
        failStore.failOn = null;
        expect(await b.read('dir/k'), old);
        await b.capabilities.leftovers!.sweep();
        await partStoreSettled(b);
        await _expectNoOrphanParts(failStore);
      }
    });

    test('an error names the caller\'s key through every part read of read, '
        'readRange and readStream', () async {
      final failStore = _FaultingCallStore();
      final b = PartStoreBackend(store: failStore, partSize: _partSize);
      addTearDown(b.dispose);
      await b.write('dir/k', seq(200, 1));
      failStore.failOn = 'readPart';
      final matcher = throwsA(
        isA<ReadError>().having((e) => e.key, 'key', 'dir/k'),
      );
      await expectLater(b.read('dir/k'), matcher);
      await expectLater(b.readRange('dir/k', start: 0, length: 10), matcher);
      await expectLater(b.readStream('dir/k').toList(), matcher);
    });

    test('an error names the caller\'s key for the record write of '
        'replaceMetadata and the record delete of delete', () async {
      final failStore = _FaultingCallStore();
      final b = PartStoreBackend(store: failStore, partSize: _partSize);
      addTearDown(b.dispose);
      await b.write('dir/k', seq(200, 1));
      failStore.failOn = 'writeRecord';
      await expectLater(
        b.replaceMetadata('dir/k', metadata: {'m': '1'}),
        throwsA(isA<WriteError>().having((e) => e.key, 'key', 'dir/k')),
      );
      failStore.failOn = 'deleteRecord';
      await expectLater(
        b.delete('dir/k'),
        throwsA(isA<WriteError>().having((e) => e.key, 'key', 'dir/k')),
      );
      failStore.failOn = null;
      expect(await b.read('dir/k'), seq(200, 1));
    });

    test('a copy error names the source key for a read and the destination '
        'key for a part put', () async {
      final failStore = _FaultingCallStore();
      final b = PartStoreBackend(store: failStore, partSize: _partSize);
      addTearDown(b.dispose);
      await b.write('dir/k', seq(200, 1));
      failStore.failOn = 'readPart';
      await expectLater(
        b.copy('dir/k', 'dir/copy'),
        throwsA(isA<ReadError>().having((e) => e.key, 'key', 'dir/k')),
      );
      failStore.failOn = 'putPart';
      await expectLater(
        b.copy('dir/k', 'dir/copy'),
        throwsA(isA<WriteError>().having((e) => e.key, 'key', 'dir/copy')),
      );
      failStore.failOn = null;
      expect(await b.exists('dir/copy'), isFalse);
      expect(await b.read('dir/k'), seq(200, 1));
    });

    test('a list or deletePrefix error names the prefix', () async {
      final failStore = _FaultingCallStore();
      final b = PartStoreBackend(store: failStore, partSize: _partSize);
      addTearDown(b.dispose);
      await b.write('p/k', seq(100, 1));
      failStore.failOn = 'listRecords';
      await expectLater(
        b.listPage('p/', limit: 10),
        throwsA(isA<ReadError>().having((e) => e.key, 'key', 'p/')),
      );
      await expectLater(
        b.deletePrefix('p/'),
        throwsA(isA<ReadError>().having((e) => e.key, 'key', 'p/')),
      );
      failStore.failOn = 'deleteRecord';
      await expectLater(
        b.deletePrefix('p/'),
        throwsA(isA<WriteError>().having((e) => e.key, 'key', 'p/')),
      );
      failStore.failOn = null;
      await b.deletePrefix('p/');
      expect(await b.exists('p/k'), isFalse);
      await partStoreSettled(b);
      await b.capabilities.leftovers!.sweep();
      await _expectNoOrphanParts(failStore);
    });

    test('an object replaced at every look is a ReadError to a read and a '
        'WriteBusyError to a copy', () async {
      final store = _ReplacedAtEveryLook();
      final b = PartStoreBackend(store: store, partSize: _partSize);
      final other = PartStoreBackend(store: store, partSize: _partSize);
      addTearDown(b.dispose);
      addTearDown(other.dispose);
      await b.write('k', seq(200, 1));
      await other.exists('k');
      store.replace = () => other.write('k', seq(200, 2));
      await expectLater(
        b.read('k'),
        throwsA(isA<ReadError>().having((e) => e.key, 'key', 'k')),
      );
      await expectLater(
        b.readStream('k').drain<void>(),
        throwsA(isA<ReadError>().having((e) => e.key, 'key', 'k')),
      );
      await expectLater(
        b.copy('k', 'to'),
        throwsA(isA<WriteBusyError>().having((e) => e.key, 'key', 'k')),
      );
      store.replace = null;
      expect(await b.exists('to'), isFalse);
      expect(await b.read('k'), seq(200, 2));
    });

    test('a store that always fails the check gives a WriteBusyError after 32 '
        'rounds and leaves no part behind', () async {
      final refuseStore = _AlwaysRefuseStore();
      final b = PartStoreBackend(store: refuseStore, partSize: _partSize);
      addTearDown(b.dispose);
      final old = seq(10, 1);
      await b.write('k', old);
      final partsBefore = refuseStore.partCount;
      refuseStore.refuse = true;
      await expectLater(
        b.write('k', seq(200, 2)),
        throwsA(
          isA<WriteBusyError>().having(
            (e) => e.cause,
            'cause',
            contains('kept changing'),
          ),
        ),
      );
      expect(refuseStore.refused, 32);
      expect(refuseStore.partCount, partsBefore);
      expect(await b.read('k'), old);
      await partStoreSettled(b);
      await b.capabilities.leftovers!.sweep();
      await _expectNoOrphanParts(refuseStore);
    });

    test('two instances that each add one to a counter make every increment '
        'count', () async {
      final shared = ForwardingPartStore.memory(maxValueBytes: _limit);
      final a = PartStoreBackend(store: shared, partSize: _partSize);
      final b = PartStoreBackend(store: shared, partSize: _partSize);
      addTearDown(a.dispose);
      addTearDown(b.dispose);
      Uint8List text(int value) => Uint8List.fromList('$value'.codeUnits);

      Future<void> viaMetadata(PartStoreBackend layer) async {
        for (var i = 0; i < 500; i++) {
          for (var attempt = 0; attempt < 10000; attempt++) {
            final info = (await layer.head('n'))!;
            final value = int.parse(info.metadata['n']!);
            try {
              await layer.write(
                'n',
                text(value + 1),
                WriteOptions(
                  metadata: {'n': '${value + 1}'},
                  ifMatch: info.etag,
                ),
              );
              break;
            } on PreconditionFailedError {
              continue;
            }
          }
        }
      }

      await a.write('n', text(0), const WriteOptions(metadata: {'n': '0'}));
      await Future.wait([viaMetadata(a), viaMetadata(b)]);
      expect(String.fromCharCodes(await a.read('n')), '1000');
      expect((await a.head('n'))!.metadata, {'n': '1000'});

      Future<void> viaBytes(PartStoreBackend layer) async {
        for (var i = 0; i < 500; i++) {
          for (var attempt = 0; attempt < 10000; attempt++) {
            final etag = (await layer.head('m'))!.etag;
            final value = int.parse(
              String.fromCharCodes(await layer.read('m')),
            );
            try {
              await layer.write(
                'm',
                text(value + 1),
                WriteOptions(ifMatch: etag),
              );
              break;
            } on PreconditionFailedError {
              continue;
            }
          }
        }
      }

      await a.write('m', text(0));
      await Future.wait([viaBytes(a), viaBytes(b)]);
      expect(String.fromCharCodes(await a.read('m')), '1000');
      await a.capabilities.leftovers!.sweep();
      await partStoreSettled(a);
      await partStoreSettled(b);
      await _expectNoOrphanParts(shared);
    }, timeout: t(20));

    test('patchMetadata of different names from two Cellars at once keeps '
        'both', () async {
      final shared = ForwardingPartStore.memory(maxValueBytes: _limit);
      final a = PartStoreBackend(store: shared, partSize: _partSize);
      final b = PartStoreBackend(store: shared, partSize: _partSize);
      addTearDown(a.dispose);
      addTearDown(b.dispose);
      final cellarA = Cellar.withBackends({
        'default': a,
      }, defaultBucket: 'default');
      final cellarB = Cellar.withBackends({
        'default': b,
      }, defaultBucket: 'default');
      await cellarA.open();
      await cellarB.open();
      addTearDown(cellarA.dispose);
      addTearDown(cellarB.dispose);
      for (var round = 0; round < 200; round++) {
        await a.write(
          'k',
          seq(100, round),
          const WriteOptions(metadata: {'keep': 'me'}),
        );
        await Future.wait([
          cellarA.patchMetadata('k', set: {'a': '$round'}),
          cellarB.patchMetadata('k', set: {'b': '$round'}),
        ]);
        expect((await a.head('k'))!.metadata, {
          'keep': 'me',
          'a': '$round',
          'b': '$round',
        }, reason: 'round $round');
      }
      expect(await a.read('k'), seq(100, 199));
    }, timeout: t(20));
  });

  group('PartStoreBackend on a capped fake (law 1)', () {
    for (final limit in [1024, 400 * 1024, 1024 * 1024]) {
      test('N of $limit bytes: objects from 0 to many times N, largest '
          'value at most N', () async {
        final store = ForwardingPartStore.memory(maxValueBytes: limit);
        final backend = PartStoreBackend(store: store);
        addTearDown(backend.dispose);
        final sizes = [0, 1, limit ~/ 2, limit, limit + 1, limit * 3 + 7];
        for (var i = 0; i < sizes.length; i++) {
          final data = Uint8List.fromList(
            List.generate(sizes[i].clamp(0, 200000), (j) => (j + i) % 251),
          );
          await backend.write('k$i', data);
          expect(
            await backend.read('k$i'),
            data,
            reason: 'size ${data.length}',
          );
        }
        expect(store.largestValue, lessThanOrEqualTo(limit));
      });
    }
  });
}

extension on PartStoreBackend {
  Future<List<String>> walkKeys() async {
    final keys = <String>[];
    await for (final entry in walk('')) {
      keys.add(entry.key);
    }
    return keys..sort();
  }

  Future<List<ObjectInfo>> listWithInfo() async {
    final out = <ObjectInfo>[];
    String? cursor;
    do {
      final page = await listPage('', cursor: cursor, limit: 3, withInfo: true);
      out.addAll([for (final e in page.entries) e.info!]);
      cursor = page.cursor;
    } while (cursor != null);
    return out;
  }
}
