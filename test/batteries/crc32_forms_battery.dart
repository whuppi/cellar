/// The checksum against its plain definition, one bit at a time, on lists of
/// every kind and length: a checksum that a store kept has to keep its value.
library;

import 'dart:math';
import 'dart:typed_data';

import 'package:cellar/src/foundation/crc32.dart';
import 'package:test/test.dart';

import '../harness/timeouts.dart';

/// The CRC-32 of [bytes] by the polynomial alone, with no table, after bytes
/// whose checksum is [crc].
int _byBits(List<int> bytes, [int crc = 0]) {
  var c = crc ^ 0xFFFFFFFF;
  for (final byte in bytes) {
    c ^= byte;
    for (var k = 0; k < 8; k++) {
      c = c & 1 == 1 ? (c >> 1) ^ 0xEDB88320 : c >> 1;
    }
  }
  return (c ^ 0xFFFFFFFF) & 0xFFFFFFFF;
}

/// Holds [Crc32] to its definition.
void runCrc32FormsBattery() {
  group('Crc32 has the value its polynomial gives', () {
    final random = Random(20261228);
    Uint8List bytes(int length) => Uint8List.fromList([
      for (var i = 0; i < length; i++) random.nextInt(256),
    ]);

    test('for every length up to 64, at every offset up to 8', () {
      final all = bytes(72);
      for (var from = 0; from <= 8; from++) {
        for (var length = 0; length <= 64; length++) {
          final piece = Uint8List.sublistView(all, from, from + length);
          expect(Crc32.of(piece), _byBits(piece), reason: '$from, $length');
        }
      }
    });

    test('for random lengths cut at random places', () {
      for (var round = 0; round < 100; round++) {
        final all = bytes(random.nextInt(5000));
        final crc = Crc32();
        for (var at = 0; at < all.length;) {
          final end = min(all.length, at + 1 + random.nextInt(700));
          crc.add(Uint8List.sublistView(all, at, end));
          at = end;
        }
        expect(crc.value, _byBits(all), reason: 'round $round');
      }
    });

    test('for a list of bytes that is no Uint8List, mixed with one', () {
      final all = bytes(1001);
      final plain = [...all];
      expect(Crc32.of(plain), _byBits(all));
      expect(Crc32.of(all.asUnmodifiableView()), _byBits(all));
      final mixed = Crc32()
        ..add(plain.sublist(0, 333))
        ..add(Uint8List.sublistView(all, 333, 500))
        ..add(plain.sublist(500));
      expect(mixed.value, _byBits(all));
    });

    test('with a system\'s function in place of the tables, for lists of both '
        'kinds', () {
      var asked = 0;
      int system(int crc, Uint8List bytes) {
        asked += bytes.length;
        return _byBits(bytes, crc);
      }

      for (var round = 0; round < 50; round++) {
        final all = bytes(random.nextInt(3000));
        final crc = Crc32(system);
        var given = 0;
        asked = 0;
        for (var at = 0; at < all.length;) {
          final end = min(all.length, at + 1 + random.nextInt(700));
          final piece = Uint8List.sublistView(all, at, end);
          if (random.nextBool()) {
            crc.add(piece);
            given += piece.length;
          } else {
            crc.add([...piece]);
          }
          at = end;
        }
        expect(crc.value, Crc32.of(all), reason: 'round $round');
        expect(asked, given, reason: 'the function sums the byte lists');
      }
    });

    test('for bytes that are all zero and all 255', () {
      for (final fill in [0, 255]) {
        final all = Uint8List(4099)..fillRange(0, 4099, fill);
        expect(Crc32.of(all), _byBits(all), reason: 'fill $fill');
      }
    });
  }, timeout: t(10));
}
