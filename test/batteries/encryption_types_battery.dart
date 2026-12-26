/// The shared names and types of the encryption layer: the wrapping keys, the
/// errors, the name family and the first bytes of a seal header.
/// Platform-blind.
library;

import 'dart:typed_data';

import 'package:cellar/cellar.dart';
import 'package:cellar/src/format/binary_layout.dart';
import 'package:cellar/src/format/specs/encryption/format_2_0.dart'
    show sealHead8Layout;
import 'package:cellar/src/rules/reserved_metadata.dart'
    show isEncryptionFamilyName, isEncryptionHintName;
import 'package:test/test.dart';

/// 32 bytes, each of them [value].
Uint8List _bytes(int value) => Uint8List(32)..fillRange(0, 32, value);

WrappingKey _key(String id, [int value = 7]) => WrappingKey(id, _bytes(value));

const _place = ObjectPlace(bucket: 'photos', key: 'user/u1/a.jpg');
const _otherPlace = ObjectPlace(bucket: 'notes', key: 'b');

void runEncryptionTypesBattery() {
  group('encryption types', () {
    test('a wrapping key id is 1 to 40 of the allowed characters, the first a '
        'letter or a digit', () {
      for (final id in ['', 'a' * 41, 'a b', 'a/b', '.a', '-a', '_a']) {
        expect(
          () => WrappingKey(id, _bytes(1)),
          throwsA(isA<ArgumentError>().having((e) => e.name, 'name', 'id')),
          reason: 'id "$id"',
        );
      }
      final longest = 'AZaz09._-'.padRight(40, 'k');
      expect(longest, hasLength(40));
      expect(WrappingKey(longest, _bytes(1)).id, longest);
    });

    test('a wrapping key takes 32 bytes, and keeps a copy of them', () {
      for (final length in [31, 33]) {
        expect(
          () => WrappingKey('k1', Uint8List(length)),
          throwsA(
            isA<ArgumentError>().having((e) => e.name, 'name', 'keyBytes'),
          ),
          reason: '$length bytes',
        );
      }
      final given = _bytes(9);
      final key = WrappingKey('k1', given);
      given.fillRange(0, 32, 0);
      expect(key.keyBytes, _bytes(9));
    });

    test('a wrapping key prints its id and no byte of the key', () {
      expect(_key('k1', 0xAB).toString(), 'WrappingKey(k1)');
    });

    test('WrappingKeys.single answers its key at every place, by its id '
        'alone', () async {
      final key = _key('k1');
      final keys = WrappingKeys.single(key);
      expect(await keys.current(_place), same(key));
      expect(await keys.current(_otherPlace), same(key));
      expect(await keys.withId('k1', _place), same(key));
      expect(await keys.withId('k2', _place), isNull);
    });

    test('WrappingKeys.ring writes with the current key and finds each key by '
        'its id', () async {
      final current = _key('k3', 3);
      final retired = [_key('k1', 1), _key('k2', 2)];
      final keys = WrappingKeys.ring(current: current, retired: retired);
      expect(await keys.current(_place), same(current));
      expect(await keys.withId('k3', _place), same(current));
      expect(await keys.withId('k1', _place), same(retired[0]));
      expect(await keys.withId('k2', _place), same(retired[1]));
      expect(await keys.withId('k4', _place), isNull);
      expect(
        () => WrappingKeys.ring(current: current, retired: [_key('k3', 4)]),
        throwsArgumentError,
        reason: 'the current id again',
      );
      expect(
        () => WrappingKeys.ring(
          current: current,
          retired: [_key('k1'), _key('k1')],
        ),
        throwsArgumentError,
        reason: 'one retired id twice',
      );
    });

    test('the name family holds the seal entry and the hints, and not the '
        'older marker', () {
      expect(isEncryptionFamilyName('cellar.enc.seal'), isTrue);
      expect(isEncryptionFamilyName('cellar.enc.hint.x'), isTrue);
      expect(isEncryptionFamilyName('cellar.encrypted'), isFalse);
      expect(isEncryptionHintName('cellar.enc.seal'), isFalse);
      expect(isEncryptionHintName('cellar.enc.hint.x'), isTrue);
      expect(isEncryptionHintName('cellar.encrypted'), isFalse);
    });

    test('the first eight bytes of a seal header', () {
      expect(encodeLayout(sealHead8Layout, {'suite': 1, 'chunkExponent': 16}), [
        0x63, 0x6C, 0x72, 0x53, 0x01, 0x01, 0x10, 0x00, //
      ]);
    });

    test('each error names its key, and the unsupported form its reason and '
        'what was found', () {
      expect(
        const EncryptionKeyRejectedError('a/b').toString(),
        'EncryptionKeyRejectedError(a/b)',
      );
      expect(
        const UnencryptedObjectError('a/b').toString(),
        'UnencryptedObjectError(a/b)',
      );
      expect(
        const UnsupportedEncryptionError(
          'a/b',
          reason: UnsupportedEncryptionReason.cipherNotGiven,
          found: 9,
        ).toString(),
        'UnsupportedEncryptionError(a/b, cipherNotGiven, found: 9)',
      );
      expect(
        const UnsupportedEncryptionError(
          'a/b',
          reason: UnsupportedEncryptionReason.encryptorNotGiven,
        ).toString(),
        'UnsupportedEncryptionError(a/b, encryptorNotGiven)',
      );
    });
  });
}
