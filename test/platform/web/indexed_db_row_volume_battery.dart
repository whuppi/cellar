/// The volume row's fields (P51): the database's name is the row's `name`, and
/// `form` is `opfs` or absent, never `idb`. The row is rewritten by plain
/// IndexedDB calls, as a later build would write it.
library;

import 'dart:js_interop';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:test/test.dart';

import 'indexed_db_helpers.dart';

var _databases = 0;

/// Registers the P51 volume-row tests of IndexedDB.
void registerIndexedDbRowVolumeTests() {
  group('IndexedDB volume row: name and form', () {
    test('a volume row that holds its database as name reads back', () async {
      final name = 'cellar_row_volume_name_${_databases++}';
      final backend = IndexedDbBackend(databaseName: name);
      addTearDown(backend.dispose);
      final volumes = backend.capabilities.volumes!;
      final made = await volumes.create('db/a') as VolumeIndexedDb;
      await backend.write('k', Uint8List.fromList([1]));

      await rawPut(
        name,
        'reserved',
        'volumes/db/a'.toJS,
        <String, Object?>{'name': made.databaseName}.jsify()!,
      );

      expect(await volumes.keys(''), contains('db/a'));
      expect(await volumes.size('db/a'), isA<int>());
    });

    test('a move and a copy of a volume keep a field a later build added to '
        'its row', () async {
      final name = 'cellar_row_volume_field_${_databases++}';
      final other = IndexedDbBackend(databaseName: '${name}_other');
      addTearDown(other.dispose);
      final backend = IndexedDbBackend(databaseName: name);
      addTearDown(backend.dispose);
      final volumes = backend.capabilities.volumes!;
      final made = await volumes.create('a') as VolumeIndexedDb;
      await rawPut(
        name,
        'reserved',
        'volumes/a'.toJS,
        <String, Object?>{
          'name': made.databaseName,
          'futureField': 'kept',
        }.jsify()!,
      );
      Future<Object?> fieldOf(String database, String key) async =>
          ((await rawGet(database, 'reserved', 'volumes/$key'.toJS))!.dartify()!
              as Map)['futureField'];

      await volumes.moveTo('a', volumes, 'b');
      expect(await fieldOf(name, 'b'), 'kept');
      await volumes.copyTo('b', volumes, 'c');
      expect(await fieldOf(name, 'c'), 'kept');
      await volumes.moveTo('c', other.capabilities.volumes!, 'd');
      expect(await fieldOf('${name}_other', 'd'), 'kept');
    });

    test('a volume row whose form is idb is refused', () async {
      final name = 'cellar_row_volume_idb_${_databases++}';
      final backend = IndexedDbBackend(databaseName: name);
      addTearDown(backend.dispose);
      final volumes = backend.capabilities.volumes!;
      final made = await volumes.create('db/a') as VolumeIndexedDb;

      await rawPut(
        name,
        'reserved',
        'volumes/db/a'.toJS,
        <String, Object?>{'name': made.databaseName, 'form': 'idb'}.jsify()!,
      );

      await expectLater(
        volumes.size('db/a'),
        throwsA(isA<CorruptedMetadataError>()),
      );
    });
  });
}
