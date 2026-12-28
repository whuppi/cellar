/// The later-minor battery over the IndexedDB owner: the injection is written
/// into the `objects` rows, the `format` row and the `reserved` store by plain
/// IndexedDB calls, never through cellar, and the shared part
/// (test/batteries/later_minor_shared.dart) runs the seeds. Invoked ONLY by the
/// web suite.
library;

import 'dart:js_interop';

import 'package:cellar/backend.dart';
import 'package:test/test.dart';

import '../../batteries/later_minor_shared.dart';
import '../../harness/test_scoped_store.dart';
import '../../harness/timeouts.dart';
import 'indexed_db_helpers.dart';

var _databases = 0;

/// The reserved-store key of the format mark, and of a later minor's stranger
/// kind (S1: a later version adds a kind with no database version change).
const String _markKey = 'format';
const String _strangerKey = 'later/x';

/// The IndexedDB medium of one seed: a database the engine reopens over.
final class IndexedDbLaterMinor implements LaterMinorOwner {
  final String _name = 'cellar_later_minor_${_databases++}';

  @override
  String get label => 'indexed_db';

  @override
  StorageBackend engine(Durability? durability) => endsWithTest(
    IndexedDbBackend(databaseName: _name, durability: durability!),
  );

  @override
  Future<List<String>> objectKeys() async => [
    for (final key in await rawObjectKeys(_name))
      if (!key.startsWith('.')) key,
  ];

  Future<Map<String, Object?>> _mark() async =>
      ((await rawGet(_name, 'reserved', _markKey.toJS))!.dartify()! as Map)
          .cast<String, Object?>();

  @override
  Future<void> inject() async {
    for (final key in await objectKeys()) {
      final row = (await rawObjectRecord(_name, key))!;
      row[laterMinorField] = laterMinorFieldValue;
      await rawPut(_name, 'objects', key.toJS, row.jsify()!);
    }
    final mark = await _mark();
    mark['minor'] = laterMinorMinor;
    mark[laterMinorMarkField] = laterMinorMarkValue;
    await rawPut(_name, 'reserved', _markKey.toJS, mark.jsify()!);
    await rawPut(
      _name,
      'reserved',
      _strangerKey.toJS,
      laterMinorStrangerBytes.toJS,
    );
  }

  @override
  Future<bool> holdsField(String key) async =>
      (await rawObjectRecord(_name, key))!.containsKey(laterMinorField);

  @override
  Future<void> expectWhole(String label) async {}

  @override
  Future<void> expectReservedKept(String label) async {
    final mark = await _mark();
    expect(
      mark['minor'],
      laterMinorMinor,
      reason: '$label: the mark lost its higher minor',
    );
    expect(
      mark[laterMinorMarkField],
      laterMinorMarkValue,
      reason: '$label: the mark lost its field',
    );
    final stranger = await rawGet(_name, 'reserved', _strangerKey.toJS);
    expect(stranger, isNotNull, reason: '$label: a stranger row is gone');
    expect(
      (stranger! as JSUint8Array).toDart,
      laterMinorStrangerBytes,
      reason: '$label: a stranger row changed',
    );
  }

  @override
  Future<void> expectAfterClear(String label) async {
    expect(
      await rawGet(_name, 'reserved', _strangerKey.toJS),
      isNull,
      reason: '$label: a clear kept a stranger row, S4 says it goes',
    );
    final mark = await _mark();
    expect(
      mark['minor'],
      laterMinorMinor,
      reason: '$label: the clear lowered the minor',
    );
    expect(
      mark[laterMinorMarkField],
      laterMinorMarkValue,
      reason: '$label: the clear dropped the mark\'s field',
    );
  }
}

/// The seeds the IndexedDB owner runs: two, since a browser run is the slow one.
const List<int> _indexedDbSeeds = [1, 4];

/// Registers the IndexedDB seeds: both stacks, both durabilities.
void registerLaterMinorIndexedDbTests() => registerLaterMinorOwner(
  'indexed_db',
  IndexedDbLaterMinor.new,
  durabilities: const [Durability.relaxed, Durability.strict],
  seeds: _indexedDbSeeds,
  timeout: t(60),
);
