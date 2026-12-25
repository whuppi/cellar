/// Which call of a descriptor's flush may stand in for which: `relaxed`
/// falls back to a plain `fsync` when the barrier call fails, whatever the
/// reason; `strict` never falls back.
library;

import 'dart:io';

import 'package:cellar/src/backends/file_system/os/platform/linux/linux_errno.dart';
import 'package:cellar/src/backends/file_system/os/shared/darwin/darwin_errno.dart';
import 'package:cellar/src/backends/file_system/os/shared/unix/unix_sync.dart';
import 'package:test/test.dart';

/// Calls that record their name and return the given results (0 is success).
class Calls {
  Calls({this.barrier = 0, this.full = 0, this.plain = 0, this.error = 0});

  final int barrier;
  final int full;
  final int plain;

  /// The errno the failed call leaves behind.
  final int error;
  final List<String> made = [];

  /// The message of the failure, or null when the flush succeeded.
  String? fail(UnixSync how) => syncDescriptor(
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
    errno: () => error,
  );

  bool run(UnixSync how) => fail(how) == null;
}

void registerPosixFlushTests() {
  group('relaxed on Apple platforms', () {
    test('uses the barrier alone when it succeeds', () {
      final calls = Calls();
      expect(calls.run(UnixSync.barrierFsync), isTrue);
      expect(calls.made, ['barrier']);
    });

    test('falls back to fsync when the barrier says it is not supported', () {
      for (final unsupported in barrierUnsupportedErrnos) {
        final calls = Calls(barrier: -1, error: unsupported);
        expect(
          calls.run(UnixSync.barrierFsync),
          isTrue,
          reason: '$unsupported',
        );
        expect(calls.made, ['barrier', 'plain'], reason: '$unsupported');
      }
    });

    test(
      'throws and makes no second flush when the barrier fails with EIO',
      () {
        final calls = Calls(barrier: -1, error: 5);
        expect(calls.run(UnixSync.barrierFsync), isFalse);
        expect(calls.made, ['barrier']);
      },
    );

    test('a barrier error that is not unsupported says no fsync was tried', () {
      final message = Calls(barrier: -1, error: 5).fail(UnixSync.barrierFsync);
      expect(
        message,
        allOf(
          contains('F_BARRIERFSYNC'),
          contains('no fsync was tried after it'),
        ),
      );
      expect(message, isNot(contains('the fsync after it failed')));
    });

    test('an unsupported barrier whose fsync fails says the fsync failed', () {
      final message = Calls(
        barrier: -1,
        plain: -1,
        error: 45,
      ).fail(UnixSync.barrierFsync);
      expect(
        message,
        allOf(
          contains('F_BARRIERFSYNC'),
          contains('not supported'),
          contains('the fsync after it failed'),
        ),
      );
    });

    test('fails when the barrier and the fsync after it both fail', () {
      final calls = Calls(barrier: -1, plain: -1, error: 45);
      expect(calls.run(UnixSync.barrierFsync), isFalse);
      expect(calls.made, ['barrier', 'plain']);
    });
  });

  group('strict on Apple platforms', () {
    test('uses the full flush alone when it succeeds', () {
      final calls = Calls();
      expect(calls.run(UnixSync.fullFsync), isTrue);
      expect(calls.made, ['full']);
    });

    test('fails when the full flush fails, with no fallback', () {
      final calls = Calls(full: -1);
      expect(calls.run(UnixSync.fullFsync), isFalse);
      expect(calls.made, ['full']);
    });

    test('says the disk could not make the write durable to strict', () {
      expect(
        Calls(full: -1).fail(UnixSync.fullFsync),
        allOf(contains('F_FULLFSYNC'), contains('strict level')),
      );
    });
  });

  group('Linux and Android', () {
    test('plain fsync has no fallback', () {
      final ok = Calls();
      expect(ok.run(UnixSync.fsync), isTrue);
      expect(ok.made, ['plain']);
      final failing = Calls(plain: -1);
      expect(failing.run(UnixSync.fsync), isFalse);
      expect(failing.made, ['plain']);
    });
  });

  group('one full flush per device', () {
    test('the level goes to the last path of a device, the rest get fsync', () {
      expect(planFlushes(UnixSync.fullFsync, [1, 1, 1]), [
        UnixSync.fsync,
        UnixSync.fsync,
        UnixSync.fullFsync,
      ]);
    });

    test('a barrier goes last on its device, with fsync before it', () {
      expect(planFlushes(UnixSync.barrierFsync, [7, 7]), [
        UnixSync.fsync,
        UnixSync.barrierFsync,
      ]);
    });

    test('each device gets the level once, on its own last path', () {
      expect(planFlushes(UnixSync.fullFsync, [1, 2, 1, 2]), [
        UnixSync.fsync,
        UnixSync.fsync,
        UnixSync.fullFsync,
        UnixSync.fullFsync,
      ]);
    });

    test('a path alone on its device gets the level', () {
      expect(planFlushes(UnixSync.fullFsync, [3]), [UnixSync.fullFsync]);
    });

    test('Linux and Android flush every path with fsync', () {
      expect(planFlushes(UnixSync.fsync, [1, 1]), [
        UnixSync.fsync,
        UnixSync.fsync,
      ]);
    });

    test('a file and its folder share a device, /dev/null does not', () async {
      final dir = await Directory.systemTemp.createTemp('posix_device_');
      try {
        final a = File('${dir.path}/a')..writeAsStringSync('a');
        final b = File('${dir.path}/b')..writeAsStringSync('b');
        expect(
          posixDeviceOf(a.path, darwinErrno),
          posixDeviceOf(b.path, darwinErrno),
        );
        expect(
          posixDeviceOf(dir.path, darwinErrno),
          posixDeviceOf(a.path, darwinErrno),
        );
        expect(
          posixDeviceOf('/dev/null', darwinErrno),
          isNot(posixDeviceOf(a.path, darwinErrno)),
        );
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
          how: UnixSync.fsync,
          errno: linuxErrno,
          syncPath: (path, _) => fsyncPath(path, linuxErrno),
        );
      } on ArgumentError {
        markTestSkipped('this system has no POSIX flush');
        return;
      }
      await expectLater(
        flushPosix(
          files: const ['/no/such/cellar/file'],
          folders: const [],
          how: UnixSync.fullFsync,
          errno: linuxErrno,
          syncPath: (path, _) => fsyncPath(path, linuxErrno),
        ),
        throwsA(isA<FileSystemException>()),
      );
    });
  });
}
