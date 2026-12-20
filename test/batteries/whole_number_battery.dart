import 'package:cellar/src/backends/indexed_db/whole_number.dart';
import 'package:test/test.dart';

void runWholeNumberBattery() {
  group('wholeNumberOf', () {
    test('reads a whole number from an int or a whole double', () {
      expect(wholeNumberOf(1), 1);
      expect(wholeNumberOf(1.0), 1);
      expect(wholeNumberOf(3.0), 3);
      expect(wholeNumberOf(-3.0), -3);
      expect(wholeNumberOf(9007199254740992.0), 9007199254740992);
      expect(wholeNumberOf(-9007199254740992.0), -9007199254740992);
    });

    test('refuses a fraction, NaN, an infinity, a value past 2^53 and a non-number', () {
      expect(wholeNumberOf(1.5), isNull);
      expect(wholeNumberOf(double.nan), isNull);
      expect(wholeNumberOf(double.infinity), isNull);
      expect(wholeNumberOf(double.negativeInfinity), isNull);
      expect(wholeNumberOf(9007199254740994.0), isNull);
      expect(wholeNumberOf('1'), isNull);
      expect(wholeNumberOf(null), isNull);
    });
  });
}
