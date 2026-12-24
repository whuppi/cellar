/// The record a bucket's runner keeps beside its objects: the scope hides it
/// from every listing, size and report, and no caller can name its key —
/// pure, runs on every platform.
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/src/rules/key_validation.dart' as keys;
import 'package:test/test.dart';

import '../harness/fake_encryptor.dart';
import '../harness/in_memory_backend.dart';
import 'stored_bytes_battery.dart';

Uint8List _bytes(int length, [int salt = 1]) =>
    Uint8List.fromList([for (var i = 0; i < length; i++) (i * 7 + salt) % 251]);

/// Runs the hidden-record tests over every stack that needs no platform, with
/// and without a key prefix.
void runPureStateScopeBatteries() {
  for (final (name, make) in pureStoredBytesBackends()) {
    runStateScopeBattery(name, () => make().backend);
  }
}

/// The hidden-record tests over the backend [create] makes, with and without
/// a key prefix.
void runStateScopeBattery(String label, StorageBackend Function() create) {
  for (final prefix in <String?>[null, 'user/u1']) {
    group('hidden record: $label${prefix == null ? '' : ', key prefix'}', () {
      late StorageBackend backend;
      late StorageScope scope;

      setUp(() {
        backend = create();
        scope = StorageScope(backend, keyPrefix: prefix);
      });

      Future<void> fill() async {
        await scope.write('a/one', _bytes(30));
        await scope.write('two', _bytes(50));
      }

      test('a record written through the scope reads back, and is none '
          'before', () async {
        expect(await scope.readState(), isNull);
        await scope.writeState(_bytes(40, 3));
        expect(await scope.readState(), _bytes(40, 3));
        await scope.writeState(_bytes(10, 4));
        expect(await scope.readState(), _bytes(10, 4));
        expect(await backend.exists(scope.backendKey(keys.stateKey)), isTrue);
      });

      test('it is in no listing, and no size counts it', () async {
        await fill();
        final before = await scope.storedBytesUnder('');
        await scope.writeState(_bytes(500));

        expect(await scope.storedBytesUnder(''), before);
        expect([for (final info in await scope.list('')) info.key]..sort(), [
          'a/one',
          'two',
        ]);
        expect((await scope.listKeys('')).toList()..sort(), ['a/one', 'two']);
        final keys = <String>[];
        String? cursor;
        for (var i = 0; i < 100; i++) {
          final page = await scope.listPage('', cursor: cursor, limit: 1);
          keys.addAll([for (final entry in page.entries) entry.key]);
          cursor = page.cursor;
          if (cursor == null) break;
        }
        expect(cursor, isNull);
        expect(keys..sort(), ['a/one', 'two']);
      });

      test(
        "the encryption layer's mark is hidden as the bucket's record is",
        () async {
          await fill();
          final before = await scope.storedBytesUnder('');
          await backend.write(
            scope.backendKey(keys.encryptedStateKey),
            _bytes(20),
          );

          expect(await scope.storedBytesUnder(''), before);
          expect([for (final info in await scope.list('')) info.key]..sort(), [
            'a/one',
            'two',
          ]);
          expect((await scope.listKeys('')).toList()..sort(), ['a/one', 'two']);
          final page = await scope.listPage('', limit: 100);
          expect([for (final entry in page.entries) entry.key]..sort(), [
            'a/one',
            'two',
          ]);
        },
      );

      test('it makes no stored-bytes report through the scope', () async {
        final reporter = scope.storedBytes;
        if (reporter == null) return;
        final reports = <StoredBytesReport>[];
        final stop = reporter.listen(reports.add);
        addTearDown(stop);

        await scope.writeState(_bytes(60));
        await scope.writeState(_bytes(70));
        expect(reports, isEmpty);

        await scope.write('two', _bytes(5));
        expect(reports, isNotEmpty);
      });

      test('no caller can read, write, copy, move, list or delete its '
          'key', () async {
        const name = keys.stateKey;
        final calls = <String, FutureOr<Object?> Function()>{
          'read': () => scope.read(name),
          'readStream': () => scope.readStream(name).drain<void>(),
          'readRange': () => scope.readRange(name, start: 0, length: 1),
          'write': () => scope.write(name, _bytes(1)),
          'writeStream': () => scope.writeStream(name, Stream.value([1])),
          'head': () => scope.head(name),
          'exists': () => scope.exists(name),
          'delete': () => scope.delete(name),
          'replaceMetadata': () => scope.replaceMetadata(name),
          'patchMetadata': () => scope.patchMetadata(name),
          'copy from': () => scope.copy(name, 'x'),
          'copy to': () => scope.copy('x', name),
          'move from': () => scope.move(name, 'x'),
          'move to': () => scope.move('x', name),
          'deletePrefix': () => scope.deletePrefix(name),
          'list': () => scope.list(name),
          'listPage': () => scope.listPage(name, limit: 5),
          'materialize': () => scope.materialize(name),
          'volume at': () => scope.volumes.create(name),
          'volume delete': () => scope.volumes.delete(name),
        };
        for (final MapEntry(key: label, value: call) in calls.entries) {
          await expectLater(
            () async => call(),
            throwsA(isA<InvalidKeyError>()),
            reason: label,
          );
        }
        expect(await scope.readState(), isNull);
      });

      test('deletePrefix of the empty prefix removes it with the rest, and '
          'a narrower prefix leaves it', () async {
        await fill();
        await scope.writeState(_bytes(20));

        await scope.deletePrefix('a/');
        expect(await scope.readState(), _bytes(20));

        await scope.deletePrefix('');
        expect(await scope.readState(), isNull);
        expect(await backend.exists(scope.backendKey(keys.stateKey)), isFalse);
        expect(await scope.listKeys(''), isEmpty);
      });
    });
  }

  group('hidden record: $label, a scope above the record of another', () {
    test('a scope without a prefix never sees the record of a prefixed '
        'one', () async {
      final backend = create();
      final tenant = StorageScope(backend, keyPrefix: 'user/u1');
      final all = StorageScope(backend);
      await tenant.write('x', _bytes(10));
      await tenant.writeState(_bytes(100));

      expect(await all.listKeys(''), ['user/u1/x']);
      expect(await all.storedBytesUnder(''), await tenant.storedBytesUnder(''));
    });
  });
}

/// The record is written unencrypted: the bytes the store holds are the bytes
/// given, whatever the encryption layer would do by default.
void runStateEncryptionBattery() {
  test('the record is stored as it is under an encryption layer', () async {
    final memory = InMemoryBackend();
    final encrypted = EncryptedBackend(
      inner: memory,
      encryptor: FakeEncryptor(),
      keyResolver: const FixedKeyResolver('state'),
    );
    final scope = StorageScope(encrypted, keyPrefix: 'p');
    await scope.write('a', _bytes(20));
    await scope.writeState(_bytes(33, 9));

    expect(await memory.read('p/${keys.stateKey}'), _bytes(33, 9));
    expect(await scope.readState(), _bytes(33, 9));
    expect(await memory.read('p/a'), isNot(_bytes(20)));
  });
}
