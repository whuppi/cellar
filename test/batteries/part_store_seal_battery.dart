/// The part store's own side of a seal entry: how a write counts it, that a
/// later rewrite of it always fits, and what a move and a rewrite of cellar's
/// names do when the record changed or the store lost its answer. Over a memory
/// store, platform-blind.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/src/contract/capabilities/cellar_names_stamper.dart';
import 'package:cellar/src/contract/capabilities/object_mover.dart'
    show MetadataRewritingMover;
import 'package:cellar/src/rules/reserved_metadata.dart'
    show metaSeal, metaSealLongestValue;
import 'package:test/test.dart';

import '../harness/bytes_by.dart';
import '../harness/failing_part_store.dart';
import '../harness/forwarding_part_store.dart';
import '../harness/timeouts.dart';

/// The least limit of a store that takes a sealed object with no metadata of
/// the application, as the doc of `PartStore.maxValueBytes` says it.
const int _leastSealed = 809;

/// The bytes a record keeps free for a later version.
const int _reserve = 256;

/// The length of the base64url text of [bytes] bytes, without padding.
int _b64(int bytes) => (bytes * 4 + 2) ~/ 3;

/// A seal entry whose wrapping key id has [id] characters, with a table of
/// [runs] runs; its letters stand for the header, the grant and the table.
String _entry({int id = 1, int runs = 0}) => [
  '1',
  'h' * _b64(56),
  'g' * _b64(84 + id),
  if (runs > 0) 'r' * _b64(2 + 21 * runs),
].join('.');

Uint8List _bytes(int length, [int salt = 0]) =>
    bytesBy(length, (i) => (i * 7 + salt) % 251);

/// A store that runs a hook once, before it writes a record.
final class _BeforeWriteStore extends ForwardingPartStore {
  _BeforeWriteStore() : super.memory();

  Future<void> Function()? before;

  @override
  Future<String?> writeRecord(
    String key,
    Uint8List value, {
    String? ifMatch,
    bool ifAbsent = false,
  }) async {
    final hook = before;
    before = null;
    await hook?.call();
    return super.writeRecord(key, value, ifMatch: ifMatch, ifAbsent: ifAbsent);
  }
}

PartStoreBackend _engine(PartStore store, {int partSize = 64}) {
  final backend = PartStoreBackend(store: store, partSize: partSize);
  addTearDown(backend.dispose);
  return backend;
}

CellarNamesStamper _stamper(PartStoreBackend backend) =>
    backend.capabilities.ageStamps! as CellarNamesStamper;

MetadataRewritingMover _mover(PartStoreBackend backend) =>
    backend.capabilities.mover! as MetadataRewritingMover;

/// Metadata with [entry] as the seal entry.
Map<String, String> Function(Map<String, String>) _resealed(String entry) =>
    (metadata) => {...metadata, metaSeal: entry};

Future<Uint8List> _raw(ForwardingPartStore store, String key) async =>
    (await store.readRecord(key))!.value;

void registerPartStoreSealBattery() {
  group('part store: the room of a seal entry', () {
    Future<void> sealed(PartStoreBackend backend, String entry) => backend
        .write('a', _bytes(100), WriteOptions(metadata: {metaSeal: entry}));

    test('the entries of this battery have the lengths of the format', () {
      expect(_entry(), hasLength(192));
      expect(_entry(id: 40), hasLength(metaSealLongestValue));
      expect(_entry(id: 40, runs: 32), hasLength(metaSealLongestValue + 900));
    });

    test('$_leastSealed bytes are the least that take a sealed object, and one '
        'less stores nothing', () async {
      final store = ForwardingPartStore.memory(maxValueBytes: _leastSealed);
      await sealed(_engine(store), _entry());
      expect(store.recordKeys, contains('a'));

      final less = ForwardingPartStore.memory(maxValueBytes: _leastSealed - 1);
      await expectLater(
        sealed(_engine(less), _entry()),
        throwsA(isA<WriteError>().having((e) => e.key, 'key', 'a')),
      );
      expect(less.partCount, 0);
      expect(less.recordKeys, isEmpty);
    }, timeout: t(10));

    for (final moves in [false, true]) {
      final how = moves ? 'a move' : 'a rewrite in place';

      test('$how writes the longest entry in the least store, and the reserve '
          'stays free', () async {
        final store = ForwardingPartStore.memory(maxValueBytes: _leastSealed);
        final backend = _engine(store);
        await sealed(backend, _entry());
        final longest = _entry(id: 40);
        final key = moves ? 'b' : 'a';
        if (moves) {
          await _mover(backend)
              .moveRewritingMetadata('a', 'b', _resealed(longest));
        } else {
          await _stamper(backend).stampCellarNames('a', _resealed(longest));
        }
        expect((await backend.head(key))!.metadata, {metaSeal: longest});
        expect(await backend.read(key), _bytes(100));
        expect(
          (await _raw(store, key)).length + _reserve,
          lessThanOrEqualTo(_leastSealed),
        );
      }, timeout: t(10));

      test('$how whose entry eats into the reserve is a WriteError, and '
          'nothing changes', () async {
        // The entry fits the store's limit, and not with the reserve.
        final store = ForwardingPartStore.memory(maxValueBytes: _leastSealed);
        final backend = _engine(store);
        await sealed(backend, _entry());
        final before = await _raw(store, 'a');
        final etag = (await backend.head('a'))!.etag;
        final writes = store.recordWrites;
        final reports = <StoredBytesReport>[];
        backend.capabilities.storedBytes!.listen(reports.add);
        final tooLong = _resealed(_entry(id: 40, runs: 4));

        await expectLater(
          moves
              ? _mover(backend).moveRewritingMetadata('a', 'b', tooLong)
              : _stamper(backend).stampCellarNames('a', tooLong),
          throwsA(
            isA<WriteError>()
                .having((e) => e.key, 'key', moves ? 'b' : 'a')
                .having(
                  (e) => '${e.cause}',
                  'cause',
                  contains('$_leastSealed'),
                ),
          ),
        );

        expect(await _raw(store, 'a'), before);
        expect((await backend.head('a'))!.etag, etag);
        expect(jsonDecode(utf8.decode(before)), isNot(contains('shared')));
        expect(store.recordWrites, writes);
        expect(reports, isEmpty);
        expect(await backend.exists('b'), isFalse);
      }, timeout: t(10));
    }

    /// The least limit of a store that takes an object with [entry].
    Future<int> leastFor(String entry) async {
      for (var limit = 545; ; limit++) {
        final backend = _engine(
          ForwardingPartStore.memory(maxValueBytes: limit),
        );
        try {
          await sealed(backend, entry);
          return limit;
        } on WriteError {
          continue;
        }
      }
    }

    test('an entry counts at its longest, a run table as it is, and other text '
        'as the longer of its length and the longest', () async {
      expect(await leastFor(_entry(id: 40)), _leastSealed);
      const table = 1 + 31; // a dot and a table of one run
      for (final id in [1, 40]) {
        expect(
          await leastFor(_entry(id: id, runs: 1)),
          _leastSealed + table,
          reason: 'an id of $id characters',
        );
      }
      expect(await leastFor('2.later'), _leastSealed);
      expect(await leastFor('x' * 300), _leastSealed + 300 - 244);
      expect(await leastFor('"' * 300), _leastSealed + 600 - 244);
    }, timeout: t(30));
  });

  group('part store: a rewrite of metadata beside another change', () {
    for (final fault in [
      const WriteError('k', cause: 'the answer was lost'),
      const PreconditionFailedError('k', expected: 'a', actual: 'b'),
    ]) {
      test("a rewrite of cellar's names that landed and threw "
          '${fault.runtimeType} returns', () async {
        final store = FailingPartStore();
        final backend = _engine(store);
        await backend.write(
          'k',
          _bytes(10),
          const WriteOptions(metadata: {metaSeal: '0'}),
        );
        final etag = (await backend.head('k'))!.etag;
        store.afterWrite = (_) async {
          store.afterWrite = null;
          throw fault;
        };
        var asked = 0;
        await _stamper(backend).stampCellarNames('k', (metadata) {
          asked++;
          return {metaSeal: '${metadata[metaSeal]}+'};
        }, ifMatch: etag);
        final after = (await backend.head('k'))!;
        expect(after.metadata, {metaSeal: '0+'}, reason: 'rewritten once');
        expect(after.etag, etag);
        expect(asked, 1);
      }, timeout: t(10));
    }

    for (final moves in [false, true]) {
      test('${moves ? 'a move' : 'a rewrite in place'} that meets a change by '
          'another instance asks for the rewrite again', () async {
        final store = _BeforeWriteStore();
        final backend = _engine(store);
        final other = _engine(store);
        await backend.write(
          'k',
          _bytes(200),
          const WriteOptions(metadata: {metaSeal: 'one', 'm': '1'}),
        );
        store.before = () =>
            other.replaceMetadata('k', metadata: {metaSeal: 'two', 'm': '2'});
        Map<String, String> rewrite(Map<String, String> metadata) => {
          ...metadata,
          metaSeal: '${metadata[metaSeal]}, sealed again',
        };
        if (moves) {
          await _mover(backend).moveRewritingMetadata('k', 'to', rewrite);
        } else {
          await _stamper(backend).stampCellarNames('k', rewrite);
        }
        final key = moves ? 'to' : 'k';
        expect((await backend.head(key))!.metadata, {
          metaSeal: 'two, sealed again',
          'm': '2',
        });
        expect(await backend.read(key), _bytes(200));
      }, timeout: t(10));
    }

    test('with an etag, a change by another instance is a '
        'PreconditionFailedError', () async {
      final store = _BeforeWriteStore();
      final backend = _engine(store);
      final other = _engine(store);
      await backend.write('k', _bytes(10));
      final etag = (await backend.head('k'))!.etag;
      store.before = () => other.write('k', _bytes(20));
      await expectLater(
        _stamper(backend)
            .stampCellarNames('k', _resealed('two'), ifMatch: etag),
        throwsA(isA<PreconditionFailedError>()),
      );
      expect((await backend.head('k'))!.metadata, isEmpty);
      expect(await backend.read('k'), _bytes(20));
    }, timeout: t(10));

    test('a rewriting move copies no part, and a second one of the moved '
        'object keeps it whole', () async {
      final store = ForwardingPartStore.memory();
      final backend = _engine(store);
      await backend.write('a', _bytes(300));
      final puts = store.partPuts;
      await _mover(backend).moveRewritingMetadata('a', 'b', _resealed('1'));
      await _mover(backend).moveRewritingMetadata('b', 'c', _resealed('2'));
      expect(store.partPuts, puts);
      expect(await backend.read('c'), _bytes(300));
      expect((await backend.head('c'))!.metadata, {metaSeal: '2'});
    }, timeout: t(10));
  });
}
