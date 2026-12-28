/// The transferred objects of 1.0.0 in IndexedDB (transferred_objects.dart). The
/// databases were made by the 1.0.0 package in Chrome
/// (tool/compat/cut_1_0_0/make_web_states.sh).
library;

import 'dart:async';
import 'dart:convert';

import 'package:cellar/backend.dart';
import 'package:test/test.dart';

import '../../../tool/compat/api_2/encryptor.dart';
import '../../../tool/compat/web/idb_io.dart';
import '../../harness/test_encryption.dart';
import '../../harness/fake_encryptor.dart';
import '../../harness/transferred_objects.dart';
import 'indexed_db_helpers.dart';

/// Loads the dump of [state] into the browser, and answers its database's name.
/// [change] may alter the dump before it is loaded.
Future<String> _loaded(
  String state, [
  void Function(Map<String, Object?> dump)? change,
]) async {
  final channel = spawnHybridUri('../platform/web/idb_dump_hybrid.dart');
  final replies = StreamIterator<Object?>(channel.stream);
  try {
    channel.sink.add({
      'op': 'text',
      'path': 'test/fixtures/cut_1_0_0/web/$state.idb.json',
    });
    await replies.moveNext();
    final text = (replies.current! as Map<Object?, Object?>)['text']! as String;
    final dump = jsonDecode(text) as Map<String, Object?>;
    change?.call(dump);
    await loadDatabases(utf8.encode(jsonEncode(dump)));
  } finally {
    await replies.cancel();
    await channel.sink.close();
  }
  return '${state}__other';
}

void registerIndexedDbTransferredTests() {
  test('an encrypted object of 1.0.0 that is a header alone stays an empty one '
      'when the old database is moved out', () async {
    // The database 1.0.0 made, with the bytes of `real` cut to their header and
    // its size named 0, as an encryptor that frames no empty object leaves it.
    const state = 'transferNoLayer';
    final name = await _loaded(state, (dump) {
      final database = (dump['databases']! as List).single as Map;
      final rows = ((database['stores'] as List).single as Map)['rows'] as List;
      Map<Object?, Object?> fieldsOf(String key) {
        final row = rows.cast<Map<Object?, Object?>>().singleWhere(
          (row) => (row['key']! as Map)['v'] == key,
        );
        return (row['value']! as Map)['v']! as Map<Object?, Object?>;
      }

      final body = fieldsOf('real__g0__c0')['body']! as Map;
      final cipher = base64Decode(body['v'] as String);
      // The header of an empty object names no size.
      body['v'] = base64Encode(cipher.sublist(0, 32)..fillRange(4, 12, 0));
      final metadata = (fieldsOf('real__manifest')['metadata']! as Map)['v']!;
      for (final MapEntry(key: field, :value) in {
        'originalSize': '0',
        'totalSize': '32',
      }.entries) {
        ((metadata as Map)[field] as Map)['v'] = value;
      }
    });
    addTearDown(() => deleteDatabases([name]));
    EncryptedBackend over(IndexedDbBackend backend) => encryptedOver(
      backend,
      encryption: testEncryption(
        encryptorFormat: EncryptorFormat(
          encryptor: const TestObjectEncryptorV2(),
          keyResolver: const FixedKeyResolver('key'),
        ),
      ),
    );
    Future<void> expectEmpty(EncryptedBackend layer) async {
      expect(await layer.read('real'), isEmpty);
      expect(await layer.readStream('real').toList(), isEmpty);
      expect(await layer.readRange('real', start: 0, length: 4), isEmpty);
      final info = (await layer.head('real'))!;
      expect(info.size, 0);
      expect(info.encrypted, isTrue);
    }

    // The move out passes a key that is being read, and takes it at a later
    // open. So the reads before it have a backend of their own.
    final before = IndexedDbBackend(databaseName: name);
    await expectEmpty(over(before));
    await before.dispose();

    final backend = IndexedDbBackend(databaseName: name);
    addTearDown(backend.dispose);
    await backend.exists('real');
    await waitForOldStoreDrained(name, backend);
    final layer = over(backend);
    await expectEmpty(layer);
    await layer.replaceMetadata('real', metadata: {'m': '1'});
    await expectEmpty(layer);
  });

  for (final state in ['transferDefaultOff', 'transferNoLayer']) {
    for (final drained in [false, true]) {
      runTransferredObjects(
        'IndexedDB, $state${drained ? ', drained at the start' : ''}',
        () async {
          final name = await _loaded(state);
          final backend = IndexedDbBackend(databaseName: name);
          addTearDown(() async {
            await backend.dispose();
            await deleteDatabases([name]);
          });
          Future<void> drain() async {
            await backend.exists('copied');
            await waitForOldStoreDrained(name, backend);
          }

          if (drained) await drain();
          return (backend: backend, bytesOf: null, drain: drain);
        },
        twice: state == 'transferNoLayer',
      );
    }
  }
}
