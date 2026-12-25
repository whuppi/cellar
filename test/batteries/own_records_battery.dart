import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart';
import 'package:cellar/src/testing/kit/list_all.dart';
import 'package:test/test.dart';

import '../harness/fake_encryptor.dart';

/// The bytes of an object, and of a record: 100 each, so a total names how many
/// were counted.
final Uint8List _object = Uint8List.fromList(List.filled(100, 1));
final Uint8List _record = Uint8List.fromList(List.filled(100, 9));

/// A record this build writes, under a prefix, and one a later layer may write,
/// at the root and under a prefix. Every law holds for each: the family behaves
/// as its known members do.
const List<String> _records = [
  'p/.cellar-state',
  'p/.cellar-state-encrypted',
  '.cellar-later',
  'p/.cellar-later',
];

/// The names cellar keeps beside the objects of a bucket: a key whose last
/// segment begins with `.cellar-`. A build hides every such record and never
/// counts, evicts, copies or moves one, also one it does not know. [create]
/// makes an empty store; [encrypted] puts the encryption layer over it.
///
/// Platform-blind, so every runner calls it with the stacks it can build.
void runOwnRecordsBattery(
  String name,
  StorageBackend Function() create, {
  bool encrypted = false,
}) {
  StorageBackend stackOver(StorageBackend store) => encrypted
      ? EncryptedBackend(
          inner: store,
          encryptor: FakeEncryptor(),
          keyResolver: const FixedKeyResolver('own-records-key'),
        )
      : store;

  for (final record in _records) {
    group('Own records over $name: $record', () {
      late StorageBackend store;
      late StorageBackend stack;
      late StorageBackend otherStore;
      late Cellar cellar;

      setUp(() async {
        store = create();
        otherStore = create();
        stack = stackOver(store);
        cellar = Cellar.withBackends(
          {'main': stack, 'other': stackOver(otherStore)},
          defaultBucket: 'main',
          lifecycles: const {'main': Lifecycle()},
        );
        addTearDown(cellar.dispose);
        await cellar.open();
        await cellar.write('a', _object);
        await cellar.write('p/b', _object);
        await store.write(record, _record, const WriteOptions(encrypt: false));
      });

      Future<List<String>> recordsOf(StorageBackend of) async => [
        for (final info in await of.list(''))
          if (info.key.split('/').last == record.split('/').last &&
              info.key != '.cellar-state-encrypted')
            info.key,
      ];

      Future<void> expectKept() async {
        expect(await store.read(record), _record);
        expect(await recordsOf(store), [record]);
        expect(await recordsOf(otherStore), isEmpty);
      }

      test('no listing shows it', () async {
        expect(await cellar.listKeys(''), unorderedEquals(['a', 'p/b']));
        expect([
          for (final info in await cellar.list('')) info.key,
        ], unorderedEquals(['a', 'p/b']));
        final page = await cellar.listPage('', limit: 50);
        expect([
          for (final entry in page.entries) entry.key,
        ], unorderedEquals(['a', 'p/b']));
        if (encrypted) {
          expect([
            for (final info in await stack.list('')) info.key,
          ], unorderedEquals(['a', 'p/b']));
        }
      });

      test('no scope with a key prefix shows it', () async {
        final scope = StorageScope(stack, keyPrefix: 'p');
        expect(await scope.listKeys(''), ['b']);
      });

      test('no total counts it', () async {
        final each = (await cellar.listPage(
          'a',
          limit: 1,
        )).entries.single.storedBytes;
        expect(await cellar.storedBytes(), 2 * each);
        expect(await cellar.storedBytes(prefix: ''), 2 * each);
        expect(await cellar.storedBytes(prefix: 'p/'), each);
      });

      test('no report of the store tells of it', () async {
        final reporter = StorageScope(stack).storedBytes!;
        final heard = <StoredBytesReport>[];
        final stop = reporter.listen(heard.add);
        addTearDown(stop);
        await store.write(record, _record, const WriteOptions(encrypt: false));
        await store.delete(record);
        expect(heard, isEmpty);
      });

      test('the lifecycle never evicts it', () async {
        expect(await cellar.shrinkTo(0), 0);
        expect(await cellar.listKeys(''), isEmpty);
        await expectKept();
      });

      test('copyPrefix passes by it', () async {
        await cellar.copyPrefix('p/', 'q/');
        await cellar.copyPrefix('', '', toBucket: 'other');
        expect(
          await cellar.listKeys('', bucket: 'other'),
          unorderedEquals(['a', 'p/b', 'q/b']),
        );
        await expectKept();
      });

      test('movePrefix passes by it', () async {
        await cellar.movePrefix('p/', 'q/');
        expect(await cellar.listKeys(''), unorderedEquals(['a', 'q/b']));
        await expectKept();
      });

      test('moveBucket passes by it', () async {
        await cellar.moveBucket(fromBucket: 'main', toBucket: 'other');
        expect(await cellar.listKeys(''), isEmpty);
        expect(
          await cellar.listKeys('', bucket: 'other'),
          unorderedEquals(['a', 'p/b']),
        );
        await expectKept();
      });

      test('a prefix delete removes it with the objects of the prefix, and '
          'leaves it when it lies outside', () async {
        await cellar.deletePrefix('a');
        await expectKept();
        await cellar.deletePrefix('p/');
        expect(await store.exists(record), !record.startsWith('p/'));
        await cellar.deletePrefix('');
        expect(await store.exists(record), isFalse);
      });

      test('clearBucket removes it', () async {
        await cellar.clearBucket('main');
        expect(await store.exists(record), isFalse);
        // What a clear leaves: the encryption layer's own mark, no more.
        expect(
          [for (final info in await store.list('')) info.key],
          [if (encrypted) '.cellar-state-encrypted'],
        );
      });

      test('no call takes it as a key, a volume call included', () async {
        final refused = throwsA(isA<InvalidKeyError>());
        await expectLater(() => cellar.write(record, _object), refused);
        await expectLater(() => cellar.read(record), refused);
        await expectLater(() => cellar.copy('a', record), refused);
        await expectLater(() => cellar.move('a', record), refused);
        await expectLater(() => cellar.delete(record), refused);
        await expectLater(() => cellar.volumes.create(record), refused);
        await expectKept();
      });
    });
  }
}
