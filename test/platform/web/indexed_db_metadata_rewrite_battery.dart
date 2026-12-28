/// The two rewrites of an IndexedDB object's metadata that are cellar's own: a
/// move that gives the destination other metadata, and a stamp of cellar's own
/// names. Each is one transaction, also beside another tab. Invoked ONLY by the
/// web suite.
library;

import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/src/backends/indexed_db/indexed_db_backend_web.dart'
    show indexedDbBackendOpening, indexedDbBackendSettled;
import 'package:cellar/src/backends/indexed_db/store/object_transfers.dart'
    show debugBeforeMoveCommit;
import 'package:cellar/src/contract/capabilities/cellar_names_stamper.dart';
import 'package:cellar/src/contract/capabilities/object_mover.dart';
import 'package:test/test.dart';

import '../../harness/bytes_by.dart';
import '../../harness/timeouts.dart';
import 'indexed_db_helpers.dart';

var _databases = 0;

const _name = 'cellar.test';

Uint8List _bytes(int length) => bytesBy(length, (i) => i % 251);

/// What a rewrite of the encryption layer throws to start its move over: no
/// error of cellar.
final class _Signal implements Exception {
  const _Signal();
}

/// Two backends on one database, as two tabs are, both past their opening work.
Future<({String name, IndexedDbBackend a, IndexedDbBackend b})> _twoTabs({
  String? database,
  Durability durability = Durability.relaxed,
}) async {
  final name = database ?? 'cellar_metadata_rewrite_${_databases++}';
  final a = IndexedDbBackend(databaseName: name, durability: durability);
  final b = IndexedDbBackend(databaseName: name, durability: durability);
  addTearDown(() async {
    debugBeforeMoveCommit = null;
    await a.dispose();
    await b.dispose();
  });
  await indexedDbBackendOpening(a);
  await indexedDbBackendOpening(b);
  return (name: name, a: a, b: b);
}

MetadataRewritingMover _mover(IndexedDbBackend backend) =>
    backend.capabilities.mover! as MetadataRewritingMover;

CellarNamesStamper _stamper(IndexedDbBackend backend) =>
    backend.capabilities.ageStamps! as CellarNamesStamper;

/// A rewrite that puts [value] at [_name].
Map<String, String> Function(Map<String, String>) _to(String value) =>
    (metadata) => {...metadata, _name: value};

/// Runs [change] once, inside the next move, after the move has read both rows
/// and before its transaction.
void _beforeMoveCommit(Future<void> Function() change) {
  debugBeforeMoveCommit = () {
    debugBeforeMoveCommit = null;
    return change();
  };
}

/// Records the durability and the stores of every read-write transaction the
/// page opens from now on, as `<durability> <stores>`.
JSArray<JSString> _recordWrites() {
  final proto = globalContext
      .getProperty<JSObject>('IDBDatabase'.toJS)
      .getProperty<JSObject>('prototype'.toJS);
  final original = proto.getProperty<JSFunction>('transaction'.toJS);
  final log = JSArray<JSString>();
  final make = globalContext
      .getProperty<JSFunction>('Function'.toJS)
      .callAsConstructor<JSFunction>(
        'original'.toJS,
        'log'.toJS,
        'return function (stores, mode, options) {'
                ' if (mode === "readwrite") {'
                ' log.push((options && options.durability) + " "'
                ' + [].concat(stores).join()); }'
                ' return original.apply(this, arguments); };'
            .toJS,
      );
  proto.setProperty(
    'transaction'.toJS,
    make.callAsFunction(null, original, log),
  );
  addTearDown(() => proto.setProperty('transaction'.toJS, original));
  return log;
}

/// Runs the tests of the two rewrites over IndexedDB.
void runIndexedDbMetadataRewriteBattery() {
  group('IndexedDbBackend moves with other metadata', () {
    test('the rewrite is given the row the transaction read: a stamp of '
        'another tab just before it is kept', () async {
      final tabs = await _twoTabs();
      await tabs.a.write(
        'a',
        _bytes(100),
        const WriteOptions(
          contentType: 'c/t',
          metadata: {'m': '1', _name: '0'},
        ),
      );
      final written = (await tabs.a.head('a'))!;
      final agedFrom = DateTime.utc(2021, 2, 3);
      _beforeMoveCommit(() async {
        await _stamper(tabs.b).stampCellarNames('a', _to('stamped'));
        await tabs.b.capabilities.ageStamps!.stamp(
          'a',
          agedFrom: agedFrom,
          ifMatch: written.etag!,
        );
      });
      final seen = <Map<String, String>>[];

      await _mover(tabs.a).moveRewritingMetadata('a', 'b', (metadata) {
        seen.add({...metadata});
        return {...metadata, 'cellar.moved': metadata[_name]!};
      });

      expect(seen, [
        {'m': '1', _name: 'stamped'},
      ]);
      final info = (await tabs.b.head('b'))!;
      expect(info.metadata, {
        'm': '1',
        _name: 'stamped',
        'cellar.moved': 'stamped',
      });
      expect(info.contentType, 'c/t');
      expect(info.lastModified, written.lastModified);
      expect(info.agedFrom, agedFrom);
      expect(await tabs.b.read('b'), _bytes(100));
      expect(await tabs.b.exists('a'), isFalse);
      await expectIndexedDbNoResidue(tabs.name);
    });

    test('a move without a rewrite keeps a stamp of another tab', () async {
      final tabs = await _twoTabs();
      await tabs.a.write('a', _bytes(10));
      final etag = (await tabs.a.head('a'))!.etag!;
      final agedFrom = DateTime.utc(2021, 2, 3);
      _beforeMoveCommit(
        () => tabs.b.capabilities.ageStamps!.stamp(
          'a',
          agedFrom: agedFrom,
          ifMatch: etag,
        ),
      );

      await tabs.a.capabilities.mover!.move('a', 'b');

      expect((await tabs.a.head('b'))!.agedFrom, agedFrom);
    });

    test('a change of the metadata by another tab just before the transaction '
        'reaches the rewrite', () async {
      final tabs = await _twoTabs();
      await tabs.a.write(
        'a',
        _bytes(10),
        const WriteOptions(metadata: {'m': '1'}),
      );
      _beforeMoveCommit(
        () => tabs.b.replaceMetadata('a', metadata: {'m': '2'}),
      );

      await _mover(tabs.a).moveRewritingMetadata('a', 'b', _to('moved'));

      expect((await tabs.a.head('b'))!.metadata, {'m': '2', _name: 'moved'});
      await expectIndexedDbNoResidue(tabs.name);
    });

    for (final thrown in <Object>[
      const _Signal(),
      StateError('of the rewrite'),
      const PreconditionFailedError('a', expected: 'x', actual: 'y'),
    ]) {
      test('what the rewrite throws is what the move throws, once, and nothing '
          'changes: ${thrown.runtimeType}', () async {
        final tabs = await _twoTabs();
        await tabs.a.write('a', _bytes(10));
        await tabs.a.write('b', _bytes(20));
        final a = await rawObjectRecord(tabs.name, 'a');
        final b = await rawObjectRecord(tabs.name, 'b');
        var calls = 0;

        await expectLater(
          _mover(tabs.a).moveRewritingMetadata('a', 'b', (metadata) {
            calls++;
            throw thrown;
          }),
          throwsA(same(thrown)),
        );

        expect(calls, 1);
        expect(await rawObjectRecord(tabs.name, 'a'), a);
        expect(await rawObjectRecord(tabs.name, 'b'), b);
        await expectIndexedDbNoResidue(tabs.name);
        await _mover(tabs.a).moveRewritingMetadata('a', 'b', _to('moved'));
        expect(await tabs.b.read('b'), _bytes(10));
      });
    }
  });

  group('IndexedDbBackend stamps cellar\'s own names', () {
    test('changes that name and no other field of the row, and counts as no '
        'change for another tab', () async {
      final tabs = await _twoTabs();
      await tabs.a.write(
        'a',
        _bytes(100),
        const WriteOptions(
          contentType: 'c/t',
          metadata: {'m': '1', _name: '0'},
        ),
      );
      await tabs.a.capabilities.ageStamps!.stamp(
        'a',
        agedFrom: DateTime.utc(2021, 2, 3),
        ifMatch: (await tabs.a.head('a'))!.etag!,
      );
      final before = (await rawObjectRecord(tabs.name, 'a'))!;
      final token = await tabs.b.capabilities.otherWriters!.commitToken();

      await _stamper(tabs.a).stampCellarNames('a', _to('stamped'));

      expect(await rawObjectRecord(tabs.name, 'a'), {
        ...before,
        'metadata': {'m': '1', _name: 'stamped'},
      });
      expect(await tabs.b.capabilities.otherWriters!.commitToken(), token);
    });

    test('a rewrite that changes the caller\'s names in the map it was given '
        'is refused', () async {
      final tabs = await _twoTabs();
      await tabs.a.write(
        'a',
        _bytes(10),
        const WriteOptions(metadata: {'m': '1'}),
      );
      final before = await rawObjectRecord(tabs.name, 'a');
      for (final change in <void Function(Map<String, String>)>[
        (metadata) => metadata['m'] = '2',
        (metadata) => metadata['n'] = '2',
        (metadata) => metadata.remove('m'),
      ]) {
        await expectLater(
          _stamper(tabs.a).stampCellarNames('a', (metadata) {
            change(metadata);
            return metadata;
          }),
          throwsStateError,
        );
      }
      expect(await rawObjectRecord(tabs.name, 'a'), before);
    });

    test('what the rewrite throws is what the stamp throws', () async {
      final tabs = await _twoTabs();
      await tabs.a.write('a', _bytes(10));
      const thrown = _Signal();
      await expectLater(
        _stamper(tabs.a).stampCellarNames('a', (_) => throw thrown),
        throwsA(same(thrown)),
      );
    });

    test('a damaged row is refused with its own error, with and without '
        'ifMatch, and stays as it is', () async {
      final tabs = await _twoTabs();
      await tabs.a.write('a', _bytes(10));
      final etag = (await tabs.a.head('a'))!.etag!;
      final damaged = (await rawObjectRecord(tabs.name, 'a'))!
        ..remove('generation');
      await rawPut(tabs.name, 'objects', 'a'.toJS, damaged.jsify()!);
      var calls = 0;

      for (final ifMatch in [null, etag, 'another-etag']) {
        await expectLater(
          _stamper(tabs.a).stampCellarNames('a', (metadata) {
            calls++;
            return _to('stamped')(metadata);
          }, ifMatch: ifMatch),
          throwsA(isA<CorruptedObjectError>().having((e) => e.key, 'key', 'a')),
          reason: 'ifMatch: $ifMatch',
        );
      }

      expect(calls, 0);
      expect(await rawObjectRecord(tabs.name, 'a'), damaged);
    });

    test('a key moved away by another tab is not revived', () async {
      final tabs = await _twoTabs();
      await tabs.a.write('a', _bytes(10));
      final etag = (await tabs.a.head('a'))!.etag!;
      await tabs.b.capabilities.mover!.move('a', 'b');

      await expectLater(
        _stamper(tabs.a).stampCellarNames('a', _to('stamped')),
        throwsA(isA<ObjectNotFoundError>()),
      );
      await expectLater(
        _stamper(tabs.a).stampCellarNames('a', _to('stamped'), ifMatch: etag),
        throwsA(isA<PreconditionFailedError>()),
      );
      expect(await rawObjectKeys(tabs.name), ['b']);
    });

    test('is one transaction on the objects store, strict when durable and the '
        'bucket\'s own durability when not', () async {
      final tabs = await _twoTabs();
      await tabs.a.write('a', _bytes(10));
      await indexedDbBackendSettled(tabs.a);
      await indexedDbBackendSettled(tabs.b);
      final log = _recordWrites();

      await _stamper(tabs.a).stampCellarNames('a', _to('1'));
      await _stamper(tabs.a).stampCellarNames('a', _to('2'), durable: false);

      expect(
        [for (final entry in log.toDart) entry.toDart],
        ['strict objects', 'relaxed objects'],
      );
    });

    test('an object of the 1.0.0 layout keeps its etag', () async {
      final name = 'cellar_metadata_rewrite_${_databases++}';
      await makeOldStore(name);
      await plantPlainOldRecord(name, 'a', _bytes(10));
      final backend = IndexedDbBackend(databaseName: name);
      addTearDown(backend.dispose);
      final before = (await backend.head('a'))!;

      await _stamper(backend)
          .stampCellarNames('a', _to('stamped'), ifMatch: before.etag);

      final after = (await backend.head('a'))!;
      expect(after.etag, before.etag);
      expect(after.lastModified, before.lastModified);
      expect(after.metadata, {...before.metadata, _name: 'stamped'});
      expect(await backend.read('a'), _bytes(10));
    });
  });

  test('IndexedDbBackend: a stamp and a move of two tabs at once keep both '
      'changes, or the stamp finds no object', () async {
    final tabs = await _twoTabs();
    for (var round = 0; round < 40; round++) {
      final from = 'from$round';
      final to = 'to$round';
      await tabs.a.write(from, _bytes(10));
      var stamped = true;
      Future<void> stamp() async {
        // Lands the stamp at a different point of the move in each round.
        for (var i = 0; i < round % 10; i++) {
          await tabs.b.exists(from);
        }
        try {
          await _stamper(tabs.b).stampCellarNames(from, _to('stamped'));
        } on ObjectNotFoundError {
          stamped = false;
        }
      }

      await Future.wait([
        _mover(tabs.a).moveRewritingMetadata(
          from,
          to,
          (metadata) => {...metadata, 'cellar.moved': '1'},
        ),
        stamp(),
      ]);

      expect((await tabs.b.head(to))!.metadata, {
        'cellar.moved': '1',
        if (stamped) _name: 'stamped',
      }, reason: 'round $round');
      expect(await tabs.b.exists(from), isFalse, reason: 'round $round');
    }
  }, timeout: t(30));
}
