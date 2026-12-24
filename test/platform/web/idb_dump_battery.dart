// Browser only: an IndexedDB store written by today's code is dumped to one
// document, deleted, and loaded back; the reopened store answers the same, and
// its second dump is the same bytes. The dump also goes to a file through the
// hybrid channel and back.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart';
import 'package:cellar/src/backends/indexed_db/indexed_db_backend_web.dart'
    show indexedDbBackendOpening;
import 'package:test/test.dart';

import '../../../tool/compat/api_2/adapter.dart';
import '../../../tool/compat/core/dump.dart';
import '../../../tool/compat/core/idb_dump.dart';
import '../../../tool/compat/core/ops.dart';
import '../../../tool/compat/core/run.dart';
import '../../../tool/compat/web/idb_io.dart';
import '../../harness/timeouts.dart';

var _databases = 0;

String _name(String label) => 'cellar_dump_${label}_${_databases++}';

/// The store a driver run writes into [name], as its step-11 dump.
Future<String> _runAndDump(String name) async {
  final backend = IndexedDbBackend(databaseName: name);
  final cellar = Cellar.withBackends({
    'default': backend,
  }, defaultBucket: 'default');
  await cellar.open();
  final store = CellarCompatStore(cellar);
  final divergence = await compareToModel(store, generateOps(1, 200));
  expect(divergence, isNull, reason: '$name: $divergence');
  final dump = await StoreDump.of(store);
  await cellar.dispose();
  await backend.dispose();
  return dump;
}

/// The step-11 dump of the store [name], opened by today's code.
Future<String> _reopenedDump(String name) async {
  final backend = IndexedDbBackend(databaseName: name);
  final cellar = Cellar.withBackends({
    'default': backend,
  }, defaultBucket: 'default');
  await cellar.open();
  final dump = await StoreDump.of(CellarCompatStore(cellar));
  await cellar.dispose();
  await backend.dispose();
  return dump;
}

/// The next message of [messages].
Future<Object?> _next(StreamIterator<Object?> messages) async {
  await messages.moveNext();
  return messages.current;
}

void registerIdbDumpTests() {
  group('an IndexedDB store dumps to one file and loads back exactly', () {
    test('the driver store is dumped, deleted, loaded and dumped again to the '
        'same bytes, and opens with the same dump', () async {
      final name = _name('driver');
      final before = await _runAndDump(name);
      final first = await dumpDatabases([name]);
      await deleteDatabases([name]);
      await loadDatabases(first);
      expect(await _reopenedDump(name), before);
      expect(await dumpDatabases([name]), first);
      await deleteDatabases([name]);
    }, timeout: t(60));

    test(
      'a saved dump loads back from the file through the hybrid channel',
      () async {
        final name = _name('hybrid');
        await _runAndDump(name);
        final first = await dumpDatabases([name]);
        final channel = spawnHybridUri('../platform/web/idb_dump_hybrid.dart');
        final replies = StreamIterator<Object?>(channel.stream);
        final path = 'test-results/compat_idb_dump_hybrid.json.gz';
        channel.sink.add(<String, Object?>{
          'op': 'save',
          'path': path,
          'bytes': base64.encode(first),
        });
        expect(await _next(replies), {'ok': true});
        await deleteDatabases([name]);
        channel.sink.add(<String, Object?>{'op': 'load', 'path': path});
        final reply = (await _next(replies))! as Map<Object?, Object?>;
        await loadDatabases(base64.decode(reply['bytes']! as String));
        expect(await dumpDatabases([name]), first);
        await deleteDatabases([name]);
        await replies.cancel();
      },
      timeout: t(60),
    );

    test('an index and its rows survive a load', () async {
      final name = _name('index');
      final document = encodeIdbDump([
        DumpDatabase(
          name: name,
          version: 1,
          stores: [
            DumpStore(
              name: 'items',
              keyPath: 'a',
              autoIncrement: false,
              indexes: [
                DumpIndex(
                  name: 'byB',
                  keyPath: 'b',
                  unique: false,
                  multiEntry: false,
                ),
              ],
              rows: [
                DumpRow(null, {'a': 'x', 'b': 1}),
              ],
            ),
          ],
        ),
      ]);
      await loadDatabases(Uint8List.fromList(utf8.encode(document)));
      final read = decodeIdbDump(utf8.decode(await dumpDatabases([name])))
          .single
          .stores
          .single;
      expect(read.indexes.map((index) => index.name), ['byB']);
      expect(read.rows.single.value, {'a': 'x', 'b': 1.0});
      await deleteDatabases([name]);
    }, timeout: t(30));

    test(
      'a volume with a compound-key store and an out-of-line store is dumped '
      'and loaded back exactly',
      () async {
        final backend = IndexedDbBackend(databaseName: _name('volume_host'));
        await backend.exists('warm-up');
        await indexedDbBackendOpening(backend);
        final volume = await backend.capabilities.volumes!.create(
          'db/a',
        ) as VolumeIndexedDb;
        final name = volume.databaseName;
        await loadDatabases(
          Uint8List.fromList(
            utf8.encode(
              encodeIdbDump([
                DumpDatabase(
                  name: name,
                  version: 1,
                  stores: [
                    DumpStore(
                      name: 'engine',
                      keyPath: ['a', 'b'],
                      autoIncrement: false,
                      indexes: const [],
                      rows: [
                        DumpRow(null, {'a': 'x', 'b': 'y', 'v': 'one'}),
                      ],
                    ),
                    DumpStore(
                      name: 'plain',
                      keyPath: null,
                      autoIncrement: false,
                      indexes: const [],
                      rows: [DumpRow('k1', 'v1')],
                    ),
                  ],
                ),
              ]),
            ),
          ),
        );
        final first = await dumpDatabases([name]);
        await deleteDatabases([name]);
        await loadDatabases(first);
        expect(await dumpDatabases([name]), first);
        final stores = decodeIdbDump(utf8.decode(first)).single.stores;
        expect(stores.firstWhere((s) => s.name == 'engine').keyPath, [
          'a',
          'b',
        ]);
        expect(stores.firstWhere((s) => s.name == 'plain').keyPath, isNull);
        expect(await backend.capabilities.volumes!.keys(''), ['db/a']);
        await deleteDatabases([name]);
        await backend.deletePrefix('');
        await backend.dispose();
      },
      timeout: t(60),
    );
  });
}
