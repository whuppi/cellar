import 'dart:typed_data';

import 'package:cellar/src/foundation/crc32.dart';
import 'package:test/test.dart';

void registerCrc32Tests() {
  group('Crc32', () {
    test('the checksum of no bytes is zero', () {
      expect(Crc32().value, 0);
      expect(Crc32.of(const []), 0);
    });

    test('"123456789" is cbf43926', () {
      expect(Crc32.of('123456789'.codeUnits), 0xcbf43926);
    });

    test('other known vectors', () {
      expect(Crc32.of('a'.codeUnits), 0xe8b7be43);
      expect(
        Crc32.of('The quick brown fox jumps over the lazy dog'.codeUnits),
        0x414fa339,
      );
      expect(Crc32.of(Uint8List(4)), 0x2144df1c);
      expect(Crc32.of(Uint8List.fromList(List.filled(4, 0xFF))), 0xffffffff);
    });

    test('a split input equals the whole, wherever it is cut', () {
      final whole = Uint8List.fromList([for (var i = 0; i < 1000; i++) i * 7]);
      final expected = Crc32.of(whole);
      for (final cut in [0, 1, 3, 500, 999, 1000]) {
        final crc = Crc32()
          ..add(whole.sublist(0, cut))
          ..add(whole.sublist(cut));
        expect(crc.value, expected, reason: 'cut at $cut');
      }
    });

    test('value can be read between additions without changing the sum', () {
      final crc = Crc32()..add('12345'.codeUnits);
      final partial = crc.value;
      expect(partial, Crc32.of('12345'.codeUnits));
      crc.add('6789'.codeUnits);
      expect(crc.value, 0xcbf43926);
    });
  });
}
