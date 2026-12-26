import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/format/mark_law.dart';
import 'package:cellar/src/rules/error_rekeying.dart';
import 'package:test/test.dart';

/// Unit checks of the gate refusal's shape: what a writer or reader refusal says,
/// and what its message names.
void runGateRefusalBattery() {
  test('a writer gate refusal is readable, names the minor, and says so', () {
    final error = gateRefusal(
      owner: 'file_system',
      key: 'k',
      major: 2,
      oldestMajor: 1,
      requiredMinor: 1,
      readable: true,
    );
    expect(error.readable, isTrue);
    expect(error.requiredMinor, 1);
    expect(error.buildMinor, buildMinorOf('file_system'));
    expect(error.found <= error.opensNewest, isTrue);
    expect(error.message, isNot(contains('newer than this build')));
    expect(
      error.toString(),
      contains('needs minor 1, this build is ${buildMinorOf('file_system')}'),
    );
  });

  test(
    'a reader gate refusal is not readable and says it must not use the store',
    () {
      final error = gateRefusal(
        owner: 'file_system',
        key: 'k',
        major: 2,
        oldestMajor: 1,
        requiredMinor: 3,
        readable: false,
      );
      expect(error.readable, isFalse);
      expect(error.message, contains('must not use the store'));
    },
  );

  test('rekeying keeps both new fields', () {
    final error = gateRefusal(
      owner: 'file_system',
      key: 'k',
      major: 2,
      oldestMajor: 1,
      requiredMinor: 2,
      readable: true,
    );
    final rekeyedError = rekeyed(error, 'other') as IncompatibleStoreError;
    expect(rekeyedError.readable, isTrue);
    expect(rekeyedError.requiredMinor, 2);
    expect(rekeyedError.buildMinor, error.buildMinor);
  });

  test('a store too new for good keeps the newer-than message', () {
    final error = IncompatibleStoreError(
      found: 3,
      opensOldest: 1,
      opensNewest: 2,
    );
    expect(error.message, 'Store is newer than this build');
    expect(error.requiredMinor, isNull);
  });
}
