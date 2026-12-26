import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/contract/store_access.dart';
import 'package:cellar/src/format/mark_law.dart';
import 'package:cellar/src/foundation/generation.dart';
import 'package:cellar/src/rules/error_rekeying.dart';
import 'package:test/test.dart';

/// Unit checks of the shared pieces of the 2.0.0 freeze: the error rekeying, the
/// access ranking, the generation tokens and the mark's minor rules.
void runSharedPiecesBattery() {
  test('rekeyed keeps readable on an IncompatibleStoreError', () {
    final error = IncompatibleStoreError(
      found: 3,
      opensOldest: 1,
      opensNewest: 2,
      readable: true,
    );
    final renamed = rekeyed(error, 'a/b') as IncompatibleStoreError;
    expect(renamed.key, 'a/b');
    expect(renamed.readable, isTrue);
  });

  test(
    'worseAccess ranks readOnlyByNewerBuild between held and superseded',
    () {
      expect(
        worseAccess(
          StoreAccess.heldByOlderBuild,
          StoreAccess.readOnlyByNewerBuild,
        ),
        StoreAccess.readOnlyByNewerBuild,
      );
      expect(
        worseAccess(
          StoreAccess.readOnlyByNewerBuild,
          StoreAccess.supersededByNewerBuild,
        ),
        StoreAccess.supersededByNewerBuild,
      );
      expect(
        worseAccess(StoreAccess.free, StoreAccess.readOnlyByNewerBuild),
        StoreAccess.readOnlyByNewerBuild,
      );
    },
  );

  test('a generation token is 32 lower-case hex digits', () {
    final token = newGeneration(DateTime.utc(2026, 12, 25, 10, 30, 15, 123));
    expect(token, matches(RegExp(r'^[0-9a-f]{32}$')));
  });

  test('generationBorn answers the instant cut to the millisecond', () {
    final instant = DateTime.utc(2026, 12, 25, 10, 30, 15, 123, 456);
    final born = generationBorn(newGeneration(instant));
    expect(born.millisecondsSinceEpoch, instant.millisecondsSinceEpoch);
  });

  test('two generation tokens of one instant differ', () {
    final instant = DateTime.utc(2026, 12, 25, 10, 30, 15, 123);
    expect(newGeneration(instant), isNot(newGeneration(instant)));
  });

  test('mayWrite refuses a writer above this build\'s minor', () {
    final minor = buildMinorOf('file_system');
    expect(mayWrite('file_system', null), isTrue);
    expect(mayWrite('file_system', minor), isTrue);
    expect(mayWrite('file_system', minor + 1), isFalse);
  });

  test('mayRead refuses a reader above this build\'s minor', () {
    final minor = buildMinorOf('file_system');
    expect(mayRead('file_system', null), isTrue);
    expect(mayRead('file_system', minor), isTrue);
    expect(mayRead('file_system', minor + 1), isFalse);
  });
}
