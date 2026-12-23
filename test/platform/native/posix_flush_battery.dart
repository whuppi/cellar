/// Which call of a descriptor's flush may stand in for which: `relaxed`
/// falls back to a plain `fsync` when the barrier call fails, whatever the
/// reason; `strict` never falls back.
library;

import 'dart:io';

import 'package:cellar/src/backends/file_system/os/shared/unix/unix_sync.dart';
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

  group('one full flush per device', () {
    test('the level goes to the last path of a device, the rest get fsync', () {
      expect(planFlushes(PosixSync.fullFsync, [1, 1, 1]), [
        PosixSync.fsync,
        PosixSync.fsync,
        PosixSync.fullFsync,
      ]);
    });

    test('a barrier goes last on its device, with fsync before it', () {
      expect(planFlushes(PosixSync.barrierFsync, [7, 7]), [
        PosixSync.fsync,
        PosixSync.barrierFsync,
      ]);
    });

    test('each device gets the level once, on its own last path', () {
      expect(planFlushes(PosixSync.fullFsync, [1, 2, 1, 2]), [
        PosixSync.fsync,
        PosixSync.fsync,
        PosixSync.fullFsync,
        PosixSync.fullFsync,
      ]);
    });

    test('a path alone on its device gets the level', () {
      expect(planFlushes(PosixSync.fullFsync, [3]), [PosixSync.fullFsync]);
    });

    test('Linux and Android flush every path with fsync', () {
      expect(planFlushes(PosixSync.fsync, [1, 1]), [
        PosixSync.fsync,
        PosixSync.fsync,
      ]);
    });

    test('a file and its folder share a device, /dev/null does not', () async {
      final dir = await Directory.systemTemp.createTemp('posix_device_');
      try {
        final a = File('${dir.path}/a')..writeAsStringSync('a');
        final b = File('${dir.path}/b')..writeAsStringSync('b');
        expect(posixDeviceOf(a.path), posixDeviceOf(b.path));
        expect(posixDeviceOf(dir.path), posixDeviceOf(a.path));
        expect(posixDeviceOf('/dev/null'), isNot(posixDeviceOf(a.path)));
      } finally {
        await dir.delete(recursive: true);
      }
    }, skip: Platform.isMacOS ? null : 'st_dev is read through Darwin fstat');

    test('a flush of a missing path fails the call', () async {
      // The probe: a flush of a folder that is there. A system without the
      // POSIX calls answers with an ArgumentError, not with a disk error.
      try {
        await flushPosix(
          files: const [],
          folders: [Directory.systemTemp.path],
          how: PosixSync.fsync,
        );
      } on ArgumentError {
        markTestSkipped('this system has no POSIX flush');
        return;
      }
      await expectLater(
        flushPosix(
          files: const ['/no/such/cellar/file'],
          folders: const [],
          how: PosixSync.fullFsync,
        ),
        throwsA(isA<FileSystemException>()),
      );
    });
  });
}
