/// The key hash the eviction marks are saved by: the same number on every
/// platform and in every run — pure, runs on every platform.
library;

import 'dart:math';

import 'package:cellar/src/foundation/key_hash.dart';
import 'package:test/test.dart';

/// 32-bit FNV-1a, written the plain way with `BigInt`, for the check that the
/// package's halves-based one agrees with it.
int _reference(String key) {
  final prime = BigInt.from(0x01000193);
  final mask = BigInt.from(0xFFFFFFFF);
  var hash = BigInt.from(0x811C9DC5);
  for (final unit in key.codeUnits) {
    hash = ((hash ^ BigInt.from(unit)) * prime) & mask;
  }
  return hash.toInt();
}

void runKeyHashBattery() {
  group('keyHash', () {
    // The first three are the published FNV-1a test vectors. The rest were
    // computed with a separate program (Python, over the UTF-16 code units of
    // the key), and the last holds a surrogate pair.
    const vectors = <String, int>{
      '': 0x811C9DC5,
      'a': 0xE40C292C,
      'foobar': 0xBF9CF968,
      'photos/sunset': 0xC70D96FF,
      'café/über': 0x0D12E18C,
      '日本/😀x': 0x4F87095C,
    };
    for (final MapEntry(:key, :value) in vectors.entries) {
      test('the vector of "$key"', () {
        expect(keyHash(key), value);
      });
    }

    test('10,000 random keys equal a plain BigInt implementation', () {
      final random = Random(7);
      for (var i = 0; i < 10000; i++) {
        final length = random.nextInt(40);
        final key = String.fromCharCodes([
          for (var j = 0; j < length; j++)
            // Any code unit, including lone surrogates.
            random.nextInt(0x10000),
        ]);
        final got = keyHash(key);
        expect(got, _reference(key), reason: 'key units ${key.codeUnits}');
        expect(got, inInclusiveRange(0, 0xFFFFFFFF));
      }
    });
  });
}
