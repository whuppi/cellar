/// The stranger test of the reserved-space standard (S2, S4) on IndexedDB:
/// rows of
/// unknown kinds inside the reserved store are skipped whole by every
/// operation, stay byte for byte, and a whole-bucket clear deletes them.
/// Invoked ONLY by the web suite.
library;

import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:math';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart';
import 'package:test/test.dart';

import '../../harness/bytes_by.dart';
import '../../harness/timeouts.dart';
import 'indexed_db_helpers.dart';

var _databases = 0;

String _name() => 'cellar_stranger_${_databases++}';

Uint8List _bytes(int length, int salt) =>
    bytesBy(length, (i) => (i * 31 + salt) % 251);

String _hex(Random rng, int bytes) => [
  for (var i = 0; i < bytes; i++)
    rng.nextInt(256).toRadixString(16).padLeft(2, '0'),
].join();

Uint8List _bigOf(JSAny? raw) =>
    (raw! as JSObject).getProperty<JSUint8Array>('big'.toJS).toDart;

void runIndexedDbStrangerBattery() {
  test('the drain of a 1.0.0 store moves a record beside the objects as it '
      'moves an object, and the scope hides it before and after', () async {
    const records = ['.cellar-state', '.cellar-later', 'p/.cellar-later'];
    final name = _name();
    await makeOldStore(name);
    for (final key in ['a', ...records]) {
      await plantOldChunkedObject(name, key, _bytes(10, 1));
    }
    final backend = IndexedDbBackend(databaseName: name);
    addTearDown(backend.dispose);
    final scope = StorageScope(backend);
    expect(await scope.listKeys(''), ['a']);
    await waitForOldStoreDrained(name, backend);
    expect(await scope.listKeys(''), ['a']);
    for (final record in records) {
      expect(await backend.read(record), _bytes(10, 1), reason: record);
    }
  }, timeout: t(60));

  test('a clear leaves the format mark and the commit count, and no '
      'object', () async {
    final name = _name();
    final backend = IndexedDbBackend(databaseName: name);
    addTearDown(backend.dispose);
    for (final key in ['a', 'p/b', '.cellar-later']) {
      await backend.write(key, _bytes(10, 1));
    }
    await backend.capabilities.volumes!.create('v');
    await backend.capabilities.clearer!.clear();
    expect(await rawStringKeys(name, 'objects'), isEmpty);
    expect(await rawAllKeys(name, 'parts'), isEmpty);
    expect([
      for (final key in await rawStringKeys(name, 'reserved'))
        if (!key.startsWith('volumes/.tombstone/')) key,
    ], unorderedEquals(['commits', 'format']));
  }, timeout: t(60));

  test('strangers in the reserved store survive every object operation and a '
      'clearBucket deletes them', () async {
    final name = _name();
    await ensureStoreSchema(name);

    final rng = Random(20261218);
    final small = _bytes(128, 1);
    final big = _bytes(1024 * 1024, 2);
    final rows = [
      'futureKind/${_hex(rng, 6)}',
      'futureKind/${_hex(rng, 6)}',
      'anotherKind/${_hex(rng, 4)}/${_hex(rng, 4)}',
    ];
    final smallKey = rows[0];
    final bigKey = rows[1];
    final deepKey = rows[2];
    await rawPut(
      name,
      'reserved',
      smallKey.toJS,
      JSObject()
        ..setProperty('label'.toJS, 'stranger'.toJS)
        ..setProperty('bytes'.toJS, small.toJS),
    );
    await rawPut(
      name,
      'reserved',
      bigKey.toJS,
      JSObject()
        ..setProperty('label'.toJS, 'large'.toJS)
        ..setProperty('big'.toJS, big.toJS),
    );
    await rawPut(
      name,
      'reserved',
      deepKey.toJS,
      JSObject()..setProperty('label'.toJS, 'deep'.toJS),
    );

    Future<void> expectStrangersIntact() async {
      final smallRow = await rawGet(name, 'reserved', smallKey.toJS);
      expect(smallRow, isNotNull, reason: '$smallKey is gone');
      expect(
        (smallRow! as JSObject).getProperty<JSString>('label'.toJS).toDart,
        'stranger',
      );
      expect(
        (smallRow as JSObject).getProperty<JSUint8Array>('bytes'.toJS).toDart,
        small,
        reason: '$smallKey changed',
      );
      final bigRow = await rawGet(name, 'reserved', bigKey.toJS);
      expect(bigRow, isNotNull, reason: '$bigKey is gone');
      expect(_bigOf(bigRow), big, reason: '$bigKey changed');
      final deepRow = await rawGet(name, 'reserved', deepKey.toJS);
      expect(deepRow, isNotNull, reason: '$deepKey is gone');
      expect(
        (deepRow! as JSObject).getProperty<JSString>('label'.toJS).toDart,
        'deep',
      );
    }

    final backend = IndexedDbBackend(databaseName: name);
    addTearDown(backend.dispose);
    final cellar = Cellar.withBackends(
      {'main': backend},
      defaultBucket: 'main',
      lifecycles: {
        'main': const Lifecycle(maxBytes: 25, runInterval: Duration(days: 30)),
      },
    );
    await cellar.open();
    addTearDown(cellar.dispose);

    await cellar.write('keep', _bytes(10, 5));
    await cellar.write('p/a', _bytes(10, 6));

    expect((await cellar.listKeys(''))..sort(), ['keep', 'p/a']);
    expect([for (final info in await cellar.list('')) info.key]..sort(), [
      'keep',
      'p/a',
    ]);
    expect([await for (final entry in cellar.walk('')) entry.key]..sort(), [
      'keep',
      'p/a',
    ]);

    expect(await cellar.storedBytes(), 20);
    expect(await cellar.storedBytes(prefix: ''), 20);

    await cellar.runLifecycle();
    expect((await cellar.listKeys(''))..sort(), ['keep', 'p/a']);
    expect(await cellar.storedBytes(), 20);
    await expectStrangersIntact();

    await cellar.deletePrefix('p/');
    expect(await cellar.listKeys(''), ['keep']);
    expect(await cellar.storedBytes(), 10);
    await expectStrangersIntact();

    await cellar.deletePrefix('');
    expect(await cellar.listKeys(''), isEmpty);
    expect(await cellar.storedBytes(), 0);
    await expectStrangersIntact();

    await backend.capabilities.leftovers!.sweep();
    await expectStrangersIntact();

    await cellar.clearBucket('main');
    expect(await cellar.listKeys(''), isEmpty);
    expect(await backend.capabilities.volumes!.keys(''), isEmpty);
    for (final key in [smallKey, bigKey, deepKey]) {
      expect(
        await rawGet(name, 'reserved', key.toJS),
        isNull,
        reason: '$key survived clearBucket',
      );
    }
  }, timeout: t(60));
}
