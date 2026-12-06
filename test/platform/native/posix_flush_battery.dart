/// Which call of a descriptor's flush may stand in for which: `relaxed`
/// falls back to a plain `fsync` when the barrier call fails, whatever the
/// reason; `strict` never falls back.
library;

import 'package:cellar/src/backends/file_system/os/posix_flush.dart';
import 'package:test/test.dart';

/// Calls that record their name and return the given results (0 is success).
class Calls {
  Calls({this.barrier = 0, this.full = 0, this.plain = 0});

  final int barrier;
  final int full;
  final int plain;
  final List<String> made = [];

  bool run(PosixSync how) => syncDescriptor(
    how,
    barrier: () {
      made.add('barrier');
      return barrier;
    },
    full: () {
      made.add('full');
      return full;
    },
    plain: () {
      made.add('plain');
      return plain;
    },
  );
}

void registerPosixFlushTests() {
  group('relaxed on Apple platforms', () {
    test('uses the barrier alone when it succeeds', () {
      final calls = Calls();
      expect(calls.run(PosixSync.barrierFsync), isTrue);
      expect(calls.made, ['barrier']);
    });

    test('falls back to fsync when the barrier fails, and succeeds', () {
      final calls = Calls(barrier: -1);
      expect(calls.run(PosixSync.barrierFsync), isTrue);
      expect(calls.made, ['barrier', 'plain']);
    });

    test('fails when the barrier and the fsync after it both fail', () {
      final calls = Calls(barrier: -1, plain: -1);
      expect(calls.run(PosixSync.barrierFsync), isFalse);
      expect(calls.made, ['barrier', 'plain']);
    });
  });

  group('strict on Apple platforms', () {
    test('uses the full flush alone when it succeeds', () {
      final calls = Calls();
      expect(calls.run(PosixSync.fullFsync), isTrue);
      expect(calls.made, ['full']);
    });

    test('fails when the full flush fails, with no fallback', () {
      final calls = Calls(full: -1);
      expect(calls.run(PosixSync.fullFsync), isFalse);
      expect(calls.made, ['full']);
    });

    test('says the disk could not make the write durable to strict', () {
      expect(
        flushFailureMessage(PosixSync.fullFsync),
        allOf(contains('F_FULLFSYNC'), contains('strict level')),
      );
    });
  });

  group('Linux and Android', () {
    test('plain fsync has no fallback', () {
      final ok = Calls();
      expect(ok.run(PosixSync.fsync), isTrue);
      expect(ok.made, ['plain']);
      final failing = Calls(plain: -1);
      expect(failing.run(PosixSync.fsync), isFalse);
      expect(failing.made, ['plain']);
    });
  });
}
