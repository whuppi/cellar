/// What the part store engine keeps when a change of a record takes effect and
/// the store then says it failed, and when a clear or another instance's sweep
/// meets a write that is still filling: over a memory store, platform-blind.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/src/backends/part_store/part_store_backend.dart'
    show partStoreSettled;
import 'package:test/test.dart';

import '../harness/bytes_by.dart';
import '../harness/failing_part_store.dart';
import '../harness/forwarding_part_store.dart';
import '../harness/timeouts.dart';

const _partSize = 64;

Uint8List _bytes(int length, [int salt = 0]) =>
    bytesBy(length, (i) => (i * 7 + salt) % 251);

/// A store that answers a fault in place of a result: once, for the next change
/// of [_key], after or before the change took effect.
final class _LostAnswerStore extends ForwardingPartStore {
  _LostAnswerStore({super.conditions}) : super.memory();

  String? _key;
  bool _applied = true;
  Object? _fault;
  bool _onDelete = false;
  bool _failReadAfter = false;
  String? _failRead;

  /// The next record write of [key] throws [fault], and takes effect first
  /// when [applied] is true. With [failReadAfter] the next read of the record
  /// fails too.
  void failWrite(
    String key,
    Object fault, {
    bool applied = true,
    bool failReadAfter = false,
  }) {
    _key = key;
    _fault = fault;
    _applied = applied;
    _onDelete = false;
    _failReadAfter = failReadAfter;
  }

  /// The next record delete of [key] takes effect and throws [fault]. With
  /// [failReadAfter] the next read of the record fails too.
  void failDelete(String key, Object fault, {bool failReadAfter = false}) {
    _key = key;
    _fault = fault;
    _applied = true;
    _onDelete = true;
    _failReadAfter = failReadAfter;
  }

  /// No read fails from now on.
  void healRead() => _failRead = null;

  Object? _take(String key, {required bool delete}) {
    if (_fault == null || key != _key || delete != _onDelete) return null;
    final fault = _fault;
    _fault = null;
    if (_failReadAfter) _failRead = key;
    return fault;
  }

  @override
  Future<PartRecord?> readRecord(String key) async {
    if (key == _failRead) {
      _failRead = null;
      throw WriteError(key, cause: 'injected read fault');
    }
    return super.readRecord(key);
  }

  @override
  Future<String?> writeRecord(
    String key,
    Uint8List value, {
    String? ifMatch,
    bool ifAbsent = false,
  }) async {
    final fault = _take(key, delete: false);
    if (fault != null && !_applied) throw fault;
    final etag = await super.writeRecord(
      key,
      value,
      ifMatch: ifMatch,
      ifAbsent: ifAbsent,
    );
    if (fault != null) throw fault;
    return etag;
  }

  @override
  Future<void> deleteRecord(String key, {String? ifMatch}) async {
    final fault = _take(key, delete: true);
    await super.deleteRecord(key, ifMatch: ifMatch);
    if (fault != null) throw fault;
  }
}

/// A store that runs a hook once, before it lists generations.
final class _ListingStore extends ForwardingPartStore {
  _ListingStore({required this.holdless}) : super.memory();

  final bool holdless;
  Future<void> Function()? beforeGenerations;

  @override
  PartStoreCapabilities get capabilities => PartStoreCapabilities(
    conditions: super.capabilities.conditions,
    holds: holdless ? null : memory,
  );

  @override
  Future<PartKeyPage> listGenerations({
    String? cursor,
    required int limit,
  }) async {
    final hook = beforeGenerations;
    beforeGenerations = null;
    await hook?.call();
    return super.listGenerations(cursor: cursor, limit: limit);
  }
}

/// A store that says it checks conditions, and answers records with no etag.
final class _NoEtagStore extends ForwardingPartStore {
  _NoEtagStore() : super.memory();

  @override
  Future<PartRecord?> readRecord(String key) async {
    final record = await super.readRecord(key);
    return record == null ? null : PartRecord(value: record.value);
  }
}

PartStoreBackend _engine(ForwardingPartStore store) {
  final backend = PartStoreBackend(store: store, partSize: _partSize);
  addTearDown(backend.dispose);
  return backend;
}

/// What [call] threw, or null.
Future<Object?> _thrownBy(Future<void> Function() call) async {
  try {
    await call();
    return null;
  } on StorageError catch (error) {
    return error;
  }
}

/// Checks that no record in [store] names a part the store lacks.
Future<void> _expectEveryNamedPart(ForwardingPartStore store) async {
  for (final key in store.recordKeys) {
    if (key.startsWith('.cellar/')) continue;
    final raw =
        jsonDecode(utf8.decode((await store.readRecord(key))!.value)) as Map;
    expect(store.partIndices(raw['generation'] as String), [
      for (var i = 0; i < (raw['partCount'] as int); i++) i,
    ], reason: 'the parts the record of $key names');
  }
}

void registerPartStoreFaultsBattery() {
  group('part store: a change that took effect and reported a failure', () {
    const lost = WriteError('k', cause: 'the answer was lost');
    const retried = PreconditionFailedError('k', expected: 'a', actual: 'b');
    final before = _bytes(200, 1);
    final after = _bytes(330, 2);

    for (final conditions in [true, false]) {
      final kind = conditions ? 'with conditions' : 'without conditions';
      test('a write whose record landed and whose answer was lost reads, '
          '$kind', () async {
        final store = _LostAnswerStore(conditions: conditions);
        final backend = _engine(store);
        await backend.write('k', before);
        store.failWrite('k', lost);
        final thrown = await _thrownBy(() => backend.write('k', after));
        expect(await backend.read('k'), after);
        await _expectEveryNamedPart(store);
        expect(thrown, isNull);
      }, timeout: t(10));
    }

    test('a write with ifMatch whose own retry met its own record returns, '
        'and reads', () async {
      final store = _LostAnswerStore();
      final backend = _engine(store);
      await backend.write('k', before);
      final etag = (await backend.head('k'))!.etag;
      store.failWrite('k', retried);
      final thrown = await _thrownBy(
        () => backend.write('k', after, WriteOptions(ifMatch: etag)),
      );
      expect(await backend.read('k'), after);
      await _expectEveryNamedPart(store);
      expect(thrown, isNull);
    }, timeout: t(10));

    test('a write with ifAbsent whose own retry met its own record returns, '
        'and reads', () async {
      final store = _LostAnswerStore();
      final backend = _engine(store);
      store.failWrite('k', retried);
      final thrown = await _thrownBy(
        () => backend.write('k', after, const WriteOptions(ifAbsent: true)),
      );
      expect(await backend.read('k'), after);
      await _expectEveryNamedPart(store);
      expect(thrown, isNull);
    }, timeout: t(10));

    test('a write that did not land deletes its parts, and the object before '
        'it reads', () async {
      final store = _LostAnswerStore();
      final backend = _engine(store);
      await backend.write('k', before);
      final parts = store.partCount;
      store.failWrite('k', lost, applied: false);
      await expectLater(backend.write('k', after), throwsA(isA<WriteError>()));
      expect(store.partCount, parts);
      expect(await backend.read('k'), before);
    }, timeout: t(10));

    test('a write that landed, and whose record cannot be read then, fails '
        'and leaves its parts', () async {
      final store = _LostAnswerStore();
      final backend = _engine(store);
      await backend.write('k', before);
      store.failWrite('k', lost, failReadAfter: true);
      await expectLater(backend.write('k', after), throwsA(isA<WriteError>()));
      store.healRead();
      expect(await backend.read('k'), after);
      await _expectEveryNamedPart(store);
    }, timeout: t(10));

    for (final fault in [lost, retried]) {
      test('a move whose delete of the source landed and threw '
          '${fault.runtimeType} returns', () async {
        final store = _LostAnswerStore();
        final backend = _engine(store);
        await backend.write('k', before);
        store.failDelete('k', fault);
        final thrown = await _thrownBy(
          () => backend.capabilities.mover!.move('k', 'dest'),
        );
        expect(await backend.read('dest'), before);
        expect(await backend.exists('k'), isFalse);
        expect(thrown, isNull);
      }, timeout: t(10));
    }

    for (final fault in [lost, retried]) {
      test('a move whose write of the destination landed and threw '
          '${fault.runtimeType} returns', () async {
        final store = _LostAnswerStore();
        final backend = _engine(store);
        await backend.write('from', after);
        await backend.write('k', before);
        store.failWrite('k', fault);
        final thrown = await _thrownBy(
          () => backend.capabilities.mover!.move('from', 'k'),
        );
        expect(thrown, isNull);
        expect(await backend.read('k'), after);
        expect(await backend.exists('from'), isFalse);
        expect(
          store.partGenerations,
          hasLength(1),
          reason: 'the old k is gone',
        );
      }, timeout: t(10));

      test('a metadata change with ifMatch that landed and threw '
          '${fault.runtimeType} returns', () async {
        final store = _LostAnswerStore();
        final backend = _engine(store);
        await backend.write('k', before);
        final etag = (await backend.head('k'))!.etag;
        store.failWrite('k', fault);
        final thrown = await _thrownBy(
          () =>
              backend.replaceMetadata('k', metadata: {'n': '2'}, ifMatch: etag),
        );
        expect(thrown, isNull);
        expect((await backend.head('k'))!.metadata, {'n': '2'});
      }, timeout: t(10));
    }

    test('a metadata change that did not land fails, and changes '
        'nothing', () async {
      final store = _LostAnswerStore();
      final backend = _engine(store);
      await backend.write('k', before);
      final etag = (await backend.head('k'))!.etag;
      store.failWrite('k', lost, applied: false);
      await expectLater(
        backend.replaceMetadata('k', metadata: {'n': '2'}, ifMatch: etag),
        throwsA(isA<WriteError>()),
      );
      expect((await backend.head('k'))!.etag, etag);
    }, timeout: t(10));

    test('a delete that landed and threw returns, and reports the object '
        'gone', () async {
      final store = _LostAnswerStore();
      final backend = _engine(store);
      await backend.write('k', before);
      final etag = (await backend.head('k'))!.etag;
      final reports = <StoredBytesReport>[];
      backend.capabilities.storedBytes!.listen(reports.add);
      store.failDelete('k', lost);
      final thrown = await _thrownBy(() => backend.delete('k', ifMatch: etag));
      expect(thrown, isNull);
      expect(await backend.exists('k'), isFalse);
      expect(reports, [
        const StoredBytesChanging('k', before: 200),
        const StoredBytesChanged('k', before: 200, after: 0),
      ]);
    }, timeout: t(10));

    test('a delete that landed, and whose record cannot be read then, fails '
        'and reports that nobody knows', () async {
      final store = _LostAnswerStore();
      final backend = _engine(store);
      await backend.write('k', before);
      final reports = <StoredBytesReport>[];
      backend.capabilities.storedBytes!.listen(reports.add);
      store.failDelete('k', lost, failReadAfter: true);
      await expectLater(backend.delete('k'), throwsA(isA<WriteError>()));
      expect(reports, [
        const StoredBytesChanging('k', before: 200),
        const StoredBytesUnknown('k'),
      ]);
    }, timeout: t(10));
  });

  group('part store: a clear beside a write that is filling', () {
    for (final other in [false, true]) {
      test('the write lands whole after a clear by '
          '${other ? 'another' : 'the same'} instance', () async {
        final store = ForwardingPartStore.memory();
        final writer = _engine(store);
        final clearer = other ? _engine(store) : writer;
        await writer.write('old', _bytes(200, 3));
        final data = _bytes(5 * _partSize + 9, 4);
        const cut = 3 * _partSize;
        final started = Completer<void>();
        final go = Completer<void>();
        Stream<List<int>> body() async* {
          yield Uint8List.sublistView(data, 0, cut);
          started.complete();
          await go.future;
          yield Uint8List.sublistView(data, cut);
        }

        final writing = writer.writeStream('k', body());
        await started.future;
        expect(store.partCount, greaterThan(4), reason: 'the fill has parts');
        await clearer.capabilities.clearer!.clear();
        expect(await writer.exists('old'), isFalse);
        go.complete();
        await writing;

        expect(await writer.read('k'), data);
        expect(await clearer.read('k'), data);
        await _expectEveryNamedPart(store);
        expect(store.partGenerations, hasLength(1), reason: 'only k is left');
      }, timeout: t(10));
    }

    /// Streams `k` in two halves, runs [between] after the first, and answers
    /// what the write threw, or null.
    Future<Object?> streamedAround(
      PartStoreBackend writer,
      Future<void> Function() between,
    ) async {
      final started = Completer<void>();
      final go = Completer<void>();
      Stream<List<int>> body() async* {
        yield _bytes(3 * _partSize, 4);
        started.complete();
        await go.future;
        yield _bytes(100, 5);
      }

      final thrown = _thrownBy(() => writer.writeStream('k', body()));
      await started.future;
      await between();
      go.complete();
      return thrown;
    }

    final removers = <String, Future<void> Function(PartStoreBackend)>{
      'clears': (other) => other.capabilities.clearer!.clear(),
      'sweeps by a clock a day ahead': (other) => other.capabilities.leftovers!
          .sweep(deletionNow: DateTime.now().add(const Duration(hours: 25))),
    };
    for (final MapEntry(key: what, value: remove) in removers.entries) {
      test('without holds, a write whose parts another instance $what fails '
          'and stores nothing', () async {
        final store = FailingPartStore(holdless: true);
        final writer = _engine(store);
        final other = _engine(store);
        final thrown = await streamedAround(writer, () => remove(other));
        expect(await writer.exists('k'), isFalse);
        expect(
          thrown,
          isA<WriteError>()
              .having((e) => e.key, 'key', 'k')
              .having(
                (e) => e.cause,
                'cause',
                'the parts of the object were removed before it was committed',
              ),
        );
        expect(store.partCount, 0);
      }, timeout: t(10));
    }

    for (final holdless in [false, true]) {
      test('an object another instance commits while the clear removes parts '
          'keeps its own, ${holdless ? 'without' : 'with'} holds', () async {
        final store = _ListingStore(holdless: holdless);
        final clearer = _engine(store);
        final writer = _engine(store);
        await clearer.write('old', _bytes(200, 3));
        final data = _bytes(300, 6);
        store.beforeGenerations = () => writer.write('k', data);
        await clearer.capabilities.clearer!.clear();
        expect(await writer.read('k'), data);
        expect(await writer.exists('old'), isFalse);
        expect(store.partGenerations, hasLength(1), reason: 'only k is left');
      }, timeout: t(10));
    }

    test('a read that is open keeps its parts, and they go as it '
        'ends', () async {
      final store = ForwardingPartStore.memory();
      final backend = _engine(store);
      final data = _bytes(5 * _partSize, 7);
      await backend.write('k', data);
      final seen = <int>[];
      var cleared = false;
      await for (final piece in backend.readStream('k')) {
        seen.addAll(piece);
        if (cleared) continue;
        cleared = true;
        await backend.capabilities.clearer!.clear();
        expect(await backend.exists('k'), isFalse);
      }
      expect(seen, data);
      await partStoreSettled(backend);
      expect(store.partCount, 0);
    }, timeout: t(10));
  });
  test('part store: a record without an etag, from a store that says it checks '
      'conditions, is refused, and no write lands without its '
      'condition', () async {
    final store = _NoEtagStore();
    final backend = _engine(store);
    await backend.write('k', _bytes(100, 1));
    final named = throwsA(
      isA<StateError>().having(
        (e) => e.message,
        'message',
        contains('PartStore.readRecord must give one'),
      ),
    );
    await expectLater(backend.write('k', _bytes(100, 2)), named);
    await expectLater(backend.read('k'), named);
    expect(store.recordWrites, 2, reason: 'the mark and the first k');
  }, timeout: t(10));
}
