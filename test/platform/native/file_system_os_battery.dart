// White-box test of the NATIVE impl: imports the suffixed file directly
// (the switch's analyzer view resolves to the web stub, which cannot
// carry the io-typed `os:` parameter).
import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' show min;
import 'dart:typed_data';

import 'package:cellar/cellar.dart';
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:cellar/src/backends/file_system/os/current_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/platform/ios/ios_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/platform/macos/macos_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/platform/windows/retry_while_shared.dart';
import 'package:cellar/src/backends/file_system/os/helper_isolate.dart' as io;
import 'package:cellar/src/backends/file_system/os/platform/windows/win32_calls.dart';
import 'package:cellar/src/backends/file_system/os/platform/windows/win32_ffi_calls.dart';
import 'package:cellar/src/backends/file_system/os/platform/windows/win32_nt_status.dart';
import 'package:cellar/src/backends/file_system/os/platform/windows/win32_numbers.dart';
import 'package:cellar/src/backends/file_system/os/platform/windows/windows_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/shared/darwin/darwin_backup_exclusion.dart';
import 'package:cellar/src/testing/kit/list_all.dart';
import 'package:cellar/src/foundation/event_loop/event_loop.dart';
import 'package:test/test.dart';

import '../../harness/dart_io_win32_calls.dart';
import '../../harness/host_win32_calls.dart';
import '../../harness/real_time.dart';
import '../../harness/step_log.dart';
import '../../harness/temp_dir.dart';
import '../../harness/timeouts.dart';
import 'win32_ffi/windows_privilege.dart';

// The seam's payoff: any OS's code paths run on any machine by
// injection. (POSIX can't simulate Windows' sharing violations, so
// these prove the happy paths and the wiring — the violation branch is
// covered by the Windows CI leg.)
/// A `Win32Calls` that records the call made for each path without
/// calling ntdll, so the flush order runs on every host.
class _RecordingWindowsFlush extends DartIoWin32Calls {
  final List<(String path, bool sync)> calls = [];

  @override
  Future<void> flushNoSync(String path) async {
    calls.add((path, false));
  }

  @override
  Future<void> flushSync(String path) async {
    calls.add((path, true));
  }
}

/// The refusals a test asks for: the next [times] renames or deletes are
/// refused with [code], or every one when [times] is null.
class _Refusals {
  _Refusals(this.code, {this.times});

  final int code;
  int? times;

  /// How many renames and deletes were refused.
  int refused = 0;

  FileSystemException? next(String path) {
    final left = times;
    if (left != null && left <= 0) return null;
    times = left == null ? null : left - 1;
    refused++;
    return FileSystemException('refused', path, OSError('', code));
  }
}

/// A file whose rename and delete are refused as [_Refusals] says. Its exists
/// check is the real file's; no other member is used by the tests.
class _RefusingFile implements File {
  _RefusingFile(this._real, this._refusals);

  final File _real;
  final _Refusals _refusals;

  @override
  String get path => _real.path;

  @override
  Future<bool> exists() => _real.exists();

  @override
  Future<File> rename(String newPath) {
    final refusal = _refusals.next(path);
    if (refusal != null) return Future.error(refusal);
    return _real.rename(newPath);
  }

  @override
  Future<FileSystemEntity> delete({bool recursive = false}) {
    final refusal = _refusals.next(path);
    if (refusal != null) return Future.error(refusal);
    return _real.delete(recursive: recursive);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('${invocation.memberName} is not forwarded');
}

/// Runs [body] with every file it opens refusing as [refusals] says. The real
/// file is taken from the root zone, which has no overrides.
Future<T> _underRefusals<T>(_Refusals refusals, Future<T> Function() body) =>
    IOOverrides.runZoned(
      body,
      createFile: (path) =>
          _RefusingFile(Zone.root.run<File>(() => File(path)), refusals),
    );

/// A helper that sends each call to a real isolate, as the shared helper does:
/// a closure that cannot be sent fails there.
final class _IsolateRunHelper implements io.HelperIsolate {
  /// Like the shared helper, it holds a completer: a closure whose context
  /// reaches the helper carries this too, and cannot be sent.
  final Completer<void> _exited = Completer<void>();

  @override
  Future<R> run<R>(R Function() call) => Isolate.run(call);

  @override
  void acquire() {}

  @override
  Future<void> release() async {
    if (!_exited.isCompleted) _exited.complete();
  }

  @override
  Future<void> killForTesting() async {}
}

/// The Win32 calls of a port, scripted. Each method first throws the next
/// error its queue holds, or the error [forever] holds, and counts the call;
/// the calls that then succeed do what a Windows system does for them.
class _ScriptedCalls extends DartIoWin32Calls {
  final Map<String, List<Object>> queued = {};
  final Map<String, Object> forever = {};
  final Map<String, int> calls = {};

  void _enter(String method) {
    calls[method] = (calls[method] ?? 0) + 1;
    final always = forever[method];
    if (always != null) throw always;
    final next = queued[method];
    if (next != null && next.isNotEmpty) throw next.removeAt(0);
  }

  @override
  Future<void> flushNoSync(String path) async {
    _enter('flushNoSync');
    return super.flushNoSync(path);
  }

  @override
  Future<void> flushSync(String path) async {
    _enter('flushSync');
    return super.flushSync(path);
  }

  @override
  Future<Uint8List> readBytes(String path, {int start = 0, int? length}) async {
    _enter('readBytes');
    return super.readBytes(path, start: start, length: length);
  }

  /// The native rename succeeds without moving the file: the test checks the
  /// SDK rename was not made.
  @override
  Future<void> replaceWithPosixSemantics(String fromPath, String toPath) async {
    _enter('replaceWithPosixSemantics');
  }

  /// The native delete removes the file.
  @override
  Future<void> deleteWithPosixSemantics(String path) async {
    _enter('deleteWithPosixSemantics');
    await Zone.root.run(() => File(path).delete());
  }

  /// The native link succeeds as a copy: the test checks the link exists.
  @override
  Future<void> createHardLink(String existingPath, String linkPath) async {
    _enter('createHardLink');
    await File(existingPath).copy(linkPath);
  }
}

/// The Win32 calls of a system whose POSIX rename moves the file, and whose
/// flush after it fails with [code] when one is set.
class _RenamesThenFails extends DartIoWin32Calls {
  int? code;
  int renames = 0;

  @override
  Future<void> replaceWithPosixSemantics(String fromPath, String toPath) async {
    renames++;
    await File(fromPath).rename(toPath);
    final failure = code;
    if (failure == null) return;
    throw RenameNotFlushed(
      FileSystemException('flush failed', toPath, OSError('', failure)),
    );
  }
}

/// The Win32 calls of [_real], which note each delete in place that was made.
class _CountedDeletes implements Win32Calls {
  _CountedDeletes(this._real);

  final Win32Calls _real;

  /// The paths the system deleted in place.
  final List<String> deleted = [];

  @override
  Future<void> deleteWithPosixSemantics(String path) async {
    await _real.deleteWithPosixSemantics(path);
    deleted.add(path);
  }

  @override
  Future<void> flushNoSync(String path) => _real.flushNoSync(path);

  @override
  Future<void> flushSync(String path) => _real.flushSync(path);

  @override
  Future<Uint8List> readBytes(String path, {int start = 0, int? length}) =>
      _real.readBytes(path, start: start, length: length);

  @override
  Stream<List<int>> openRead(String path) => _real.openRead(path);

  @override
  Future<void> replaceWithPosixSemantics(String fromPath, String toPath) =>
      _real.replaceWithPosixSemantics(fromPath, toPath);

  @override
  Future<void> createHardLink(String existingPath, String linkPath) =>
      _real.createHardLink(existingPath, linkPath);

  @override
  Future<StoreLock?> tryLock(
    String path, {
    required int byte,
    required bool shared,
  }) => _real.tryLock(path, byte: byte, shared: shared);
}

void registerAppleBackupEncodingTest() {
  final apple = Platform.isMacOS || Platform.isIOS;
  test(
    'Apple backup exclusion encoding: the property layer writes cellar\'s raw '
    'bytes and reads them back',
    () async {
      final dir = await makeTempDir('os_seam_encoding_');
      addTearDown(() => dir.delete(recursive: true));
      final os =
          (Platform.isIOS ? IosFileSystemOs() : MacosFileSystemOs())
              as DarwinBackupExclusion;
      const attribute = 'com.apple.metadata:com_apple_backup_excludeItem';
      final expected = Platform.isIOS ? iosExclusionValue : macosExclusionValue;

      final other = await Directory('${dir.path}/other').create();
      expect(await os.setExclusion(other.path), isTrue);
      expect(
        await os.readRawAttribute(other.path, attribute),
        equals(expected),
      );
      expect(await os.isExcludedFromBackup(other.path), isTrue);

      final mine = await Directory('${dir.path}/cellar').create();
      expect(await os.excludeFromBackup(mine.path), isTrue);
      expect(await os.readRawAttribute(mine.path, attribute), equals(expected));
      expect(await os.isExcludedFromBackup(mine.path), isTrue);
      await os.removeOwnExclusion(mine.path);
      expect(await os.readRawAttribute(mine.path, attribute), isNull);
      expect(await os.isExcludedFromBackup(mine.path), isFalse);
    },
    skip: !apple ? 'needs an Apple host' : false,
  );
}

void registerFileSystemOsTests() {
  registerAppleBackupEncodingTest();
  group('retryWhileShared', () {
    FileSystemException refusal(int code) =>
        FileSystemException('open', 'f', OSError('refused', code));

    test('tries again after a sharing violation and answers', () async {
      var calls = 0;
      final answer = await retryWhileShared(() async {
        if (++calls < 4) throw refusal(windowsSharingViolation);
        return 7;
      }, codes: const {windowsSharingViolation});
      expect(answer, 7);
      expect(calls, 4);
    });

    test('rethrows the sharing violation once the wait has passed', () async {
      var calls = 0;
      await expectLater(
        retryWhileShared(
          () async {
            calls++;
            throw refusal(windowsSharingViolation);
          },
          codes: const {windowsSharingViolation},
          wait: const Duration(milliseconds: 30),
        ),
        throwsA(
          isA<FileSystemException>().having(
            (e) => e.osError?.errorCode,
            'code',
            windowsSharingViolation,
          ),
        ),
      );
      expect(calls, greaterThan(1));
    });

    test('throws every other error at once', () async {
      var calls = 0;
      await expectLater(
        retryWhileShared(() async {
          calls++;
          throw refusal(5);
        }, codes: const {windowsSharingViolation}),
        throwsA(isA<FileSystemException>()),
      );
      expect(calls, 1);
    });
  });

  group('WindowsFileSystemOs and the flush after a rename', () {
    late Directory dir;
    late _RenamesThenFails calls;

    setUp(() async {
      dir = await makeTempDir('win_rename_flush_');
      calls = _RenamesThenFails();
    });
    tearDown(() => dir.delete(recursive: true));

    // An error of the device, one the port waits for, and one that says the
    // volume does not take the POSIX rename: the file has moved in each case.
    for (final code in [1117, windowsAccessDenied, winErrorInvalidFunction]) {
      test('a flush that fails with $code fails the rename at once, and the '
          'rename is not made again', () async {
        final os = WindowsFileSystemOs(calls: calls);
        final from = File('${dir.path}/from')..writeAsStringSync('new');
        calls.code = code;
        await expectLater(
          os.renameOver(from.path, '${dir.path}/to'),
          throwsA(
            isA<FileSystemException>().having(
              (e) => e.osError?.errorCode,
              'code',
              code,
            ),
          ),
        );
        expect(calls.renames, 1);
        expect(File('${dir.path}/to').readAsStringSync(), 'new');

        // The volume still takes the POSIX rename.
        calls.code = null;
        File('${dir.path}/again').writeAsStringSync('again');
        await os.renameOver('${dir.path}/again', '${dir.path}/to');
        expect(calls.renames, 2);
      });
    }

    for (final level in Durability.values) {
      test('a write at ${level.name} whose rename is not flushed is a '
          'WriteError', () async {
        final backend = fileSystemBackendWithSeams(
          '${dir.path}/bucket',
          os: WindowsFileSystemOs(calls: calls),
          durability: level,
        );
        await backend.write('k', Uint8List(3));
        calls.code = 1117;
        await expectLater(
          backend.write('k', Uint8List(4)),
          throwsA(isA<WriteError>()),
        );
        calls.code = null;
        await backend.dispose();
      });
    }
  });

  group('WindowsFileSystemOs.deleteFile against refusals', () {
    late Directory dir;
    late String path;

    setUp(() async {
      dir = await makeTempDir('win_delete_refusal_');
      path = '${dir.path}/held';
      File(path).writeAsStringSync('held');
    });

    tearDown(() => dir.delete(recursive: true));

    // The refusals are injected into `File.rename` and `File.delete`. The
    // delete in place is a call of ntdll that no override reaches, so the tests
    // that count refusals of both use calls that take no POSIX delete, on every
    // host; the real call has its own tests below.
    test('an access denial refused three times is tried again, and the file '
        'is gone with nothing thrown', () async {
      final refusals = _Refusals(windowsAccessDenied, times: 3);
      await _underRefusals(
        refusals,
        () =>
            WindowsFileSystemOs(calls: const DartIoWin32Calls())
                .deleteFile(path),
      );
      expect(refusals.refused, 3);
      expect(File(path).existsSync(), isFalse);
    });

    test('a file whose rename aside is refused is deleted in place through the '
        'written-through call, never by a plain delete', () async {
      final refusals = _Refusals(windowsAccessDenied);
      final calls = _ScriptedCalls();
      await _underRefusals(
        refusals,
        () => WindowsFileSystemOs(calls: calls).deleteFile(path),
      );
      expect(refusals.refused, 1, reason: 'the rename alone was refused');
      expect(calls.calls['deleteWithPosixSemantics'], 1);
      expect(File(path).existsSync(), isFalse);
    });

    test('a file that another program holds waits, and each try begins with '
        'the rename aside', () async {
      final refusals = _Refusals(windowsSharingViolation, times: 2);
      final calls = _ScriptedCalls()
        ..queued['deleteWithPosixSemantics'] = [
          for (var i = 0; i < 2; i++)
            FileSystemException(
              'delete failed',
              path,
              const OSError('', windowsSharingViolation),
            ),
        ];
      await _underRefusals(
        refusals,
        () => WindowsFileSystemOs(calls: calls).deleteFile(path),
      );
      expect(refusals.refused, 2);
      expect(calls.calls['deleteWithPosixSemantics'], 2);
      expect(File(path).existsSync(), isFalse);
      expect(dir.listSync(), isEmpty, reason: 'the tombstone went too');
    });

    for (final code in [
      winErrorInvalidParameter,
      winErrorNotSupported,
      winErrorInvalidFunction,
    ]) {
      test('a volume that refuses the POSIX delete with $code gets the plain '
          'delete, and is not asked again', () async {
        final calls = _ScriptedCalls()
          ..forever['deleteWithPosixSemantics'] = FileSystemException(
            'delete failed',
            path,
            OSError('', code),
          );
        final os = WindowsFileSystemOs(calls: calls);
        await _underRefusals(
          _Refusals(notSameDevice, times: 1),
          () => os.deleteFile(path),
        );
        expect(File(path).existsSync(), isFalse);
        File(path).writeAsStringSync('held');
        await _underRefusals(
          _Refusals(notSameDevice, times: 1),
          () => os.deleteFile(path),
        );
        expect(File(path).existsSync(), isFalse);
        expect(calls.calls['deleteWithPosixSemantics'], 1);
      });
    }

    test('on Windows, with the rename aside refused by the test, the real '
        'delete in place removes the name at once, and an open reader goes '
        'on', () async {
      final calls = _CountedDeletes(hostWin32Calls());
      final os = WindowsFileSystemOs(calls: calls);
      final reader = StreamIterator(os.openRead(path));
      expect(await reader.moveNext(), isTrue);
      final refusals = _Refusals(windowsAccessDenied);
      await _underRefusals(refusals, () => os.deleteFile(path));
      expect(refusals.refused, 1, reason: 'no plain delete was asked for');
      expect(calls.deleted, [path]);
      expect(File(path).existsSync(), isFalse);
      expect(dir.listSync(), isEmpty, reason: 'nothing was renamed aside');
      expect(String.fromCharCodes(reader.current), 'held');
      await reader.cancel();
    }, testOn: 'windows');

    test('on Windows, a folder whose access list takes no new name gets the '
        'delete in place', () async {
      final calls = _CountedDeletes(hostWin32Calls());
      final closed = await ClosedFolder.close(dir.path);
      try {
        await expectLater(
          File(path).rename('${dir.path}/aside'),
          throwsA(
            isA<FileSystemException>().having(
              (e) => e.osError?.errorCode,
              'code',
              windowsAccessDenied,
            ),
          ),
          reason: 'the folder takes a new name',
        );
        await WindowsFileSystemOs(calls: calls).deleteFile(path);
        expect(calls.deleted, [path]);
        expect(File(path).existsSync(), isFalse);
        expect(dir.listSync(), isEmpty);
      } finally {
        await closed.open();
      }
    }, testOn: 'windows');

    test('an access denial refused for the whole wait is thrown with its code, '
        'and the file is still there', () async {
      final refusals = _Refusals(windowsAccessDenied);
      await expectLater(
        _underRefusals(
          refusals,
          () =>
              WindowsFileSystemOs(calls: const DartIoWin32Calls())
                  .deleteFile(path),
        ),
        throwsA(
          isA<FileSystemException>().having(
            (e) => e.osError?.errorCode,
            'code',
            windowsAccessDenied,
          ),
        ),
      );
      expect(refusals.refused, greaterThan(2));
      expect(File(path).existsSync(), isTrue);
    });

    test('a refusal with any other code is thrown at once, after one rename '
        'and one delete', () async {
      final refusals = _Refusals(notSameDevice);
      await expectLater(
        _underRefusals(
          refusals,
          () =>
              WindowsFileSystemOs(calls: const DartIoWin32Calls())
                  .deleteFile(path),
        ),
        throwsA(
          isA<FileSystemException>().having(
            (e) => e.osError?.errorCode,
            'code',
            notSameDevice,
          ),
        ),
      );
      expect(refusals.refused, 2);
      expect(File(path).existsSync(), isTrue);
    });
  });

  group('the closures given to the helper', () {
    // Each call the Windows port sends to the helper goes through a real
    // isolate here: an unsendable closure fails on the way, on every host. The
    // native library may not load on this host; the call then fails in the
    // isolate with its own error, and that is not what this test looks for.
    test('every call the Windows port makes through the helper can be sent to '
        'an isolate', () async {
      final dir = await makeTempDir('win_sendable_');
      addTearDown(() => dir.delete(recursive: true));
      final path = '${dir.path}/held';
      File(path).writeAsBytesSync([1, 2, 3]);
      final calls = Win32FfiCalls(helperIsolate: _IsolateRunHelper());
      final unsendable = <String>[];

      Future<void> attempt(String call, Future<void> Function() make) async {
        try {
          await make();
        } on Object catch (error) {
          if (error.toString().contains('unsendable')) unsendable.add(call);
        }
      }

      await attempt('readBytes', () async {
        await calls.readBytes(path);
      });
      await attempt('openRead', () async {
        await calls.openRead(path).drain<void>();
      });
      await attempt('flushNoSync', () => calls.flushNoSync(path));
      await attempt('flushSync', () => calls.flushSync(path));
      await attempt(
        'replaceWithPosixSemantics',
        () => calls.replaceWithPosixSemantics(path, '${dir.path}/moved'),
      );
      await attempt(
        'deleteWithPosixSemantics',
        () => calls.deleteWithPosixSemantics(path),
      );
      await attempt(
        'createHardLink',
        () => calls.createHardLink(path, '${dir.path}/linked'),
      );
      expect(unsendable, isEmpty, reason: 'these closures cannot be sent');
    });
  });

  group('the native calls, scripted', () {
    late Directory dir;

    setUp(() async {
      dir = await makeTempDir('win_scripted_');
      addTearDown(() => dir.delete(recursive: true));
    });

    String write(String name, List<int> bytes) {
      final path = '${dir.path}/$name';
      File(path).writeAsBytesSync(bytes);
      return path;
    }

    WindowsFileSystemOs port(_ScriptedCalls calls) => WindowsFileSystemOs(
      calls: calls,
      refusalWait: const Duration(milliseconds: 40),
    );

    FileSystemException refusal(int code) =>
        FileSystemException('open failed', 'p', OSError('refused', code));

    const bytes = [1, 2, 3];

    test('a read refused with 33 or 303 is tried again, and answers the bytes '
        'on the third call', () async {
      for (final code in [lockViolation, windowsDeletePending]) {
        final calls = _ScriptedCalls()
          ..queued['readBytes'] = [refusal(code), refusal(code)];
        final read = await port(calls).readFile(write('r$code', bytes));
        expect(read, bytes, reason: '$code');
        expect(calls.calls['readBytes'], 3, reason: '$code');
      }
    });

    test('a prefix and a range refused with 32 are tried again', () async {
      final calls = _ScriptedCalls()
        ..queued['readBytes'] = [refusal(windowsSharingViolation)];
      final path = write('prefix', bytes);
      expect(await port(calls).readFilePrefix(path, max: 3), bytes);
      calls.queued['readBytes'] = [refusal(windowsSharingViolation)];
      expect(await port(calls).readFileRange(path, start: 1, length: 2), [
        2,
        3,
      ]);
    });

    test(
      'a read refused with access denied is thrown at once, with one call',
      () async {
        final calls = _ScriptedCalls()
          ..queued['readBytes'] = [refusal(windowsAccessDenied)];
        await expectLater(
          port(calls).readFile(write('denied', bytes)),
          throwsA(
            isA<FileSystemException>().having(
              (e) => e.osError?.errorCode,
              'code',
              windowsAccessDenied,
            ),
          ),
        );
        expect(calls.calls['readBytes'], 1);
      },
    );

    test('a read refused with 32 on every call is thrown with code 32 after '
        'the wait', () async {
      final calls = _ScriptedCalls()
        ..forever['readBytes'] = refusal(windowsSharingViolation);
      final start = DateTime.now();
      await expectLater(
        port(calls).readFile(write('forever', bytes)),
        throwsA(
          isA<FileSystemException>().having(
            (e) => e.osError?.errorCode,
            'code',
            windowsSharingViolation,
          ),
        ),
      );
      final took = DateTime.now().difference(start);
      expect(took, greaterThanOrEqualTo(const Duration(milliseconds: 40)));
      expect(took, lessThan(const Duration(milliseconds: 400)));
      expect(calls.calls['readBytes'], greaterThan(1));
    });

    test('a flush of two files refused with 32 on the first is tried again, '
        'and both are flushed', () async {
      final calls = _ScriptedCalls()
        ..queued['flushNoSync'] = [refusal(windowsSharingViolation)];
      await port(calls).flush(
        files: [write('f1', bytes), write('f2', bytes)],
        folders: const [],
        level: Durability.strict,
      );
      expect(calls.calls['flushNoSync'], 2);
      expect(calls.calls['flushSync'], 1);
    });

    test('a hard link refused with 32 once is made', () async {
      final calls = _ScriptedCalls()
        ..queued['createHardLink'] = [refusal(windowsSharingViolation)];
      final existing = write('link-src', bytes);
      await port(calls).hardLink(existing, '${dir.path}/link-made');
      expect(File('${dir.path}/link-made').existsSync(), isTrue);
      expect(calls.calls['createHardLink'], 2);
    });

    test('a hard link whose source is missing passes its PathNotFoundException '
        'through at once', () async {
      final existing = '${dir.path}/missing';
      final calls = _ScriptedCalls()
        ..queued['createHardLink'] = [
          PathNotFoundException(existing, OSError('refused', 2), 'link failed'),
        ];
      await expectLater(
        port(calls).hardLink(existing, '${dir.path}/link-missing'),
        throwsA(isA<PathNotFoundException>()),
      );
      expect(calls.calls['createHardLink'], 1);
    });

    test('a hard link refused with code 1 is thrown at once', () async {
      final calls = _ScriptedCalls()
        ..queued['createHardLink'] = [
          FileSystemException('link failed', 'x', OSError('refused', 1)),
        ];
      await expectLater(
        port(calls)
            .hardLink(write('link-one', bytes), '${dir.path}/link-one-b'),
        throwsA(
          isA<FileSystemException>().having(
            (e) => e.osError?.errorCode,
            'code',
            1,
          ),
        ),
      );
      expect(calls.calls['createHardLink'], 1);
    });

    test('a rename the native call refuses with 50 is made by the SDK, and a '
        'second rename does not ask the native call again', () async {
      final calls = _ScriptedCalls()
        ..queued['replaceWithPosixSemantics'] = [
          FileSystemException('rename failed', 'a', OSError('refused', 50)),
        ];
      final os = port(calls);
      final from = write('rn-from', bytes);
      final to = '${dir.path}/rn-to';
      await os.renameOver(from, to);
      expect(File(to).readAsBytesSync(), bytes);
      expect(File(from).existsSync(), isFalse);

      final from2 = write('rn-from2', bytes);
      final to2 = '${dir.path}/rn-to2';
      await os.renameOver(from2, to2);
      expect(File(to2).existsSync(), isTrue);
      expect(calls.calls['replaceWithPosixSemantics'], 1);
    });

    test('a rename the native call refuses with 32 twice, then accepts, never '
        'asks the SDK to rename', () async {
      final calls = _ScriptedCalls()
        ..queued['replaceWithPosixSemantics'] = [
          refusal(windowsSharingViolation),
          refusal(windowsSharingViolation),
        ];
      final from = write('rn32', bytes);
      await port(calls).renameOver(from, '${dir.path}/rn32-to');
      expect(File(from).existsSync(), isTrue);
      expect(calls.calls['replaceWithPosixSemantics'], 3);
    });

    test('a rename the native call refuses with access denied on every call is '
        'thrown with code 5 after the wait', () async {
      final calls = _ScriptedCalls()
        ..forever['replaceWithPosixSemantics'] = refusal(windowsAccessDenied);
      await expectLater(
        port(calls).renameOver(write('rn5', bytes), '${dir.path}/rn5-to'),
        throwsA(
          isA<FileSystemException>().having(
            (e) => e.osError?.errorCode,
            'code',
            windowsAccessDenied,
          ),
        ),
      );
      expect(calls.calls['replaceWithPosixSemantics'], greaterThan(1));
    });
  });

  group('the NT numbers', () {
    test('ntPathOf maps each form of an absolute path', () {
      expect(ntPathOf(r'\\?\C:\a\b'), r'\??\C:\a\b');
      expect(ntPathOf(r'\\?\UNC\srv\share\a'), r'\??\UNC\srv\share\a');
      expect(ntPathOf(r'\\.\C:\a'), r'\??\C:\a');
      expect(ntPathOf(r'\\srv\share\a'), r'\??\UNC\srv\share\a');
      expect(ntPathOf(r'X:\a\b'), r'\??\X:\a\b');
    });

    test('ntPathOf refuses anything else with an ArgumentError', () {
      for (final path in ['a\\b', r'\a', 'C:a', '', r'\\']) {
        expect(
          () => ntPathOf(path),
          throwsA(isA<ArgumentError>()),
          reason: path,
        );
      }
    });

    test('ntFailure takes the code of each status cellar names', () {
      // Each row is a status and its Win32 code.
      const rows = <(int, int)>[
        (0xC0000002, 1),
        (0xC0000003, 87),
        (0xC000000D, 87),
        (0xC0000010, 1),
        (0xC0000022, 5),
        (0xC0000034, 2),
        (0xC0000035, 183),
        (0xC000003A, 3),
        (0xC0000043, 32),
        (0xC0000054, 33),
        (0xC0000055, 33),
        (0xC0000056, 303),
        (0xC00000BA, 336),
        (0xC00000BB, 50),
      ];
      for (final (status, code) in rows) {
        final failure = ntFailure(
          NtOperation.open,
          'p',
          status - 0x100000000,
          toDos: (_) => throw StateError('the table answers every row'),
        );
        expect(
          failure.osError?.errorCode,
          code,
          reason: '0x${status.toRadixString(16)}',
        );
      }
    });

    test('ntFailure takes the code the system names for any other status', () {
      final failure = ntFailure(
        NtOperation.open,
        'p',
        0xC0000005 - 0x100000000,
        toDos: (status) => status == 0xC0000005 ? 999 : -1,
      );
      expect(failure.osError?.errorCode, 999);
    });

    test('ntFailure has the message of its operation, and the status in its '
        'OSError', () {
      final failure = ntFailure(
        NtOperation.open,
        'p',
        0xC0000043 - 0x100000000,
        toDos: (_) => 0,
      );
      expect(failure.message, 'open failed');
      expect(failure.path, 'p');
      expect(failure.osError?.message, 'NTSTATUS 0xC0000043');
    });
  });

  group('WindowsFileSystemOs.flush', () {
    for (final level in Durability.values) {
      test('writes every file but the last without a device sync, then syncs '
          'the last at ${level.name}', () async {
        final calls = _RecordingWindowsFlush();
        await WindowsFileSystemOs(calls: calls).flush(
          files: const ['/a', '/b', '/c'],
          folders: const [],
          level: level,
        );
        expect(calls.calls, [('/a', false), ('/b', false), ('/c', true)]);
      });

      test('one file is one device flush at ${level.name}', () async {
        final calls = _RecordingWindowsFlush();
        await WindowsFileSystemOs(calls: calls)
            .flush(files: const ['/a'], folders: const [], level: level);
        expect(calls.calls, [('/a', true)]);
      });
    }

    test('no files makes no call, and folders are ignored', () async {
      final calls = _RecordingWindowsFlush();
      await WindowsFileSystemOs(calls: calls).flush(
        files: const [],
        folders: const ['/missing'],
        level: Durability.strict,
      );
      expect(calls.calls, isEmpty);
    });

    test('the ntdll path flushes two files at both levels', () async {
      final dir = await makeTempDir('win_flush_');
      addTearDown(() => dir.delete(recursive: true));
      final first = File('${dir.path}\\a')
        ..writeAsBytesSync(Uint8List.fromList([1, 2, 3]));
      final second = File('${dir.path}\\b')
        ..writeAsBytesSync(Uint8List.fromList([4, 5, 6]));
      for (final level in Durability.values) {
        await WindowsFileSystemOs(calls: hostWin32Calls()).flush(
          files: [first.path, second.path],
          folders: const [],
          level: level,
        );
        expect(await first.readAsBytes(), [1, 2, 3]);
        expect(await second.readAsBytes(), [4, 5, 6]);
      }
    }, skip: !Platform.isWindows ? 'calls ntdll.dll' : false);
  });

  group('FileSystemOs injection', () {
    test('Windows tombstone delete executes anywhere and leaves no '
        'residue when nothing holds the file', () async {
      final dir = await makeTempDir('os_seam_');
      addTearDown(() => dir.delete(recursive: true));
      final backend = fileSystemBackendWithSeams(
        dir.path,
        os: WindowsFileSystemOs(calls: hostWin32Calls()),
      );
      addTearDown(backend.dispose);

      await backend.write('doc', Uint8List.fromList([1, 2, 3]));
      await backend.delete('doc');

      expect(await backend.exists('doc'), isFalse);
      // The rename→delete dance completed: no tombstone left behind.
      final leftovers = await dir
          .list(recursive: true)
          .where((e) => e.path.contains(WindowsFileSystemOs.tombstoneSuffix))
          .toList();
      expect(leftovers, isEmpty);
    });

    test('Windows renameOver replaces an existing object on write', () async {
      final dir = await makeTempDir('os_seam_');
      addTearDown(() => dir.delete(recursive: true));
      final backend = fileSystemBackendWithSeams(
        dir.path,
        os: WindowsFileSystemOs(calls: hostWin32Calls()),
      );
      addTearDown(backend.dispose);

      await backend.write('k', Uint8List.fromList([1]));
      await backend.writeStream('k', Stream.value(Uint8List.fromList([9, 9])));
      expect(await backend.read('k'), Uint8List.fromList([9, 9]));
    });

    test(
      'Windows renameOver onto an existing file that no handle holds '
      'leaves the new bytes under the name',
      () async {
        final dir = await makeTempDir('os_seam_win_');
        addTearDown(() => dir.delete(recursive: true));
        final from = File('${dir.path}/from');
        final to = File('${dir.path}/to');
        await from.writeAsBytes([9, 9]);
        await to.writeAsBytes([1]);

        await WindowsFileSystemOs(calls: hostWin32Calls())
            .renameOver(from.path, to.path);

        expect(await to.readAsBytes(), Uint8List.fromList([9, 9]));
        expect(await from.exists(), isFalse);
      },
      skip: !Platform.isWindows
          ? 'the single-step replace is a Windows call'
          : false,
    );

    test(
      'Windows renameOver replaces a file that a handle with delete sharing '
      'holds open, in one step: the holder keeps the file it opened',
      () async {
        final dir = await makeTempDir('os_seam_win_');
        addTearDown(() => dir.delete(recursive: true));
        final from = File('${dir.path}\\from');
        final to = File('${dir.path}\\to');
        await from.writeAsBytes([9, 9]);
        // Two read chunks of the old file, so the holder still has bytes to
        // read after the rename.
        await to.writeAsBytes(List.filled(2 * 65536, 1));
        // The seam's own streamed read holds a handle with delete sharing,
        // as a virus scanner or an indexer does; paused after its first
        // chunk, it keeps the file open.
        final held = <int>[];
        final firstChunk = Completer<void>();
        final holderDone = Completer<void>();
        late final StreamSubscription<List<int>> holder;
        holder = WindowsFileSystemOs(calls: hostWin32Calls())
            .openRead(to.path)
            .listen(
              (chunk) {
                held.addAll(chunk);
                if (!firstChunk.isCompleted) {
                  holder.pause();
                  firstChunk.complete();
                }
              },
              onDone: holderDone.complete,
              onError: holderDone.completeError,
            );
        addTearDown(holder.cancel);
        await firstChunk.future.boundedStep(
          const Duration(seconds: 5),
          'the holder reads its first chunk',
        );
        // Every change of a name in the folder, as Windows reports it: a
        // destination moved aside first shows as a change of a tombstone.
        final changes = <String>[];
        final firstChange = Completer<void>();
        final watch = dir.watch().listen((event) {
          changes.add('$event');
          if (!firstChange.isCompleted) firstChange.complete();
        });
        addTearDown(watch.cancel);

        await WindowsFileSystemOs(calls: hostWin32Calls())
            .renameOver(from.path, to.path);

        expect(await to.readAsBytes(), Uint8List.fromList([9, 9]));
        expect(await from.exists(), isFalse);
        await firstChange.future.boundedStep(
          const Duration(seconds: 5),
          'the watch sees the rename',
        );
        await givenTime(
          const Duration(milliseconds: 200),
          stays: 'the watch sees no tombstone rename',
        );
        expect(changes, isNotEmpty, reason: 'the watch saw the rename');
        expect(
          changes.where(
            (change) => change.contains(WindowsFileSystemOs.tombstoneSuffix),
          ),
          isEmpty,
          reason: 'the old file was never moved aside',
        );
        holder.resume();
        await holderDone.future.boundedStep(
          const Duration(seconds: 5),
          'the holder reads to the end',
        );
        expect(held.length, 2 * 65536, reason: 'the holder read the old file');
        expect(
          held.every((byte) => byte == 1),
          isTrue,
          reason: 'the holder reads the old file, never the new one',
        );
        expect(
          [for (final entity in dir.listSync()) entity.uri.pathSegments.last],
          ['to'],
          reason: 'nothing was moved aside',
        );
      },
      timeout: t(20),
      skip: !Platform.isWindows ? 'a Windows handle' : false,
    );

    test(
      'Windows renameOver waits for a handle without delete sharing, and the '
      'name answers with the old file until the rename is through',
      () async {
        final dir = await makeTempDir('os_seam_win_');
        addTearDown(() => dir.delete(recursive: true));
        final from = File('${dir.path}\\from');
        final to = File('${dir.path}\\to');
        await from.writeAsBytes([9, 9]);
        await to.writeAsBytes([1]);
        final holder = await to.open();
        var held = true;
        addTearDown(() async {
          if (held) await holder.close();
        });

        var through = false;
        final rename = WindowsFileSystemOs(calls: hostWin32Calls())
            .renameOver(from.path, to.path)
            .whenComplete(() => through = true);
        await givenTime(
          const Duration(milliseconds: 50),
          stays: 'the rename waits while the handle is open',
        );
        expect(through, isFalse);
        expect(to.existsSync(), isTrue);
        held = false;
        await holder.close();
        await rename;

        expect(await to.readAsBytes(), Uint8List.fromList([9, 9]));
      },
      skip: !Platform.isWindows ? 'a Windows handle' : false,
    );

    test(
      'Windows: a streamed read in flight stops neither an overwrite nor a '
      'delete of its key, and reads the object it opened to the end',
      () async {
        final dir = await makeTempDir('os_seam_win_');
        addTearDown(() => dir.delete(recursive: true));
        final backend = FileSystemBackend(dir.path);
        addTearDown(backend.dispose);
        final old = Uint8List(300000)..fillRange(0, 300000, 7);
        await backend.write('k', old);

        Future<List<int>> restOf(StreamIterator<List<int>> stream) async {
          final bytes = [...stream.current];
          while (await stream.moveNext()) {
            bytes.addAll(stream.current);
          }
          return bytes;
        }

        final first = StreamIterator(backend.readStream('k'));
        expect(await first.moveNext(), isTrue);
        // A handle without delete sharing fails this write with a
        // `WriteError`, after a second of trying.
        await backend.write('k', Uint8List.fromList([1, 2, 3]));
        expect(await backend.read('k'), Uint8List.fromList([1, 2, 3]));
        expect(await restOf(first), old);

        await backend.write('k', old);
        final second = StreamIterator(backend.readStream('k'));
        expect(await second.moveNext(), isTrue);
        await backend.delete('k');
        expect(await backend.exists('k'), isFalse);
        expect(await restOf(second), old);
      },
      skip: !Platform.isWindows ? 'a Windows handle' : false,
    );

    test(
      'a file replaced over and over is never absent to a cellar reader '
      'that opens it all along',
      () async {
        final dir = await makeTempDir('os_seam_replace_');
        addTearDown(() => dir.delete(recursive: true));
        final sep = Platform.pathSeparator;
        final path = '${dir.path}${sep}object';
        await File(path).writeAsBytes([0]);

        var replacing = true;
        final replaced = Isolate.run(() async {
          final os = currentFileSystemOs();
          for (var round = 1; round <= 400; round++) {
            final temp = '$path.next';
            await File(temp).writeAsBytes([round & 0xff]);
            await os.renameOver(temp, path);
          }
        }).whenComplete(() => replacing = false);

        var reads = 0;
        final absent = <String>[];
        final os = WindowsFileSystemOs(calls: hostWin32Calls());
        while (replacing) {
          try {
            await os.readFilePrefix(path, max: 1);
            reads++;
          } on PathNotFoundException catch (error) {
            absent.add('$error');
          }
        }
        await replaced;

        expect(absent, isEmpty);
        expect(reads, greaterThan(0));
      },
      timeout: t(15),
      skip: !Platform.isWindows ? 'Windows read sharing' : false,
    );

    test(
      'readFile reads a whole file, prefix, and a range near its end',
      () async {
        final dir = await makeTempDir('os_seam_read_');
        addTearDown(() => dir.delete(recursive: true));
        final path = '${dir.path}${Platform.pathSeparator}object';
        final written = Uint8List.fromList(
          List<int>.generate(4 * 1024 * 1024 + 123, (i) => i % 251),
        );
        await File(path).writeAsBytes(written);
        final os = WindowsFileSystemOs(calls: hostWin32Calls());

        expect(await os.readFile(path), written);
        expect(
          await os.readFilePrefix(path, max: 4096),
          written.sublist(0, 4096),
        );
        expect(
          await os.readFileRange(
            path,
            start: written.length - 8192,
            length: 8192,
          ),
          written.sublist(written.length - 8192),
        );
      },
    );

    test('a file and a range are read whole at every length around a slice, '
        'and end where the file ends', () async {
      final dir = await makeTempDir('os_seam_slices_');
      addTearDown(() => dir.delete(recursive: true));
      final path = '${dir.path}${Platform.pathSeparator}object';
      const slice = 1024 * 1024;
      final os = currentFileSystemOs();
      for (final length in [0, 1, slice - 1, slice, slice + 1, 3 * slice + 5]) {
        final written = Uint8List.fromList(
          List<int>.generate(length, (i) => (i * 7 + 3) & 0xFF),
        );
        await File(path).writeAsBytes(written);
        expect(await os.readFile(path), written, reason: '$length');
        for (final (start, wanted) in [
          (0, length),
          (0, length + 10 * slice),
          (length ~/ 2, 2 * slice),
          (length, 2 * slice),
          (length + 5, 2 * slice),
        ]) {
          expect(
            await os.readFileRange(path, start: start, length: wanted),
            written.sublist(min(start, length), min(start + wanted, length)),
            reason: '$wanted from $start of $length',
          );
        }
      }
    }, timeout: t(15));

    test(
      'the path of a listed folder is resolved once, not for every name',
      () {
        const names = 20000;
        final asked = 'C:/${List.filled(24, 'folder').join('/')}';
        final listed = '${listingPath(asked)}\\000123';
        int least(void Function() work) {
          var least = 1 << 62;
          for (var run = 0; run < 7; run++) {
            final clock = Stopwatch()..start();
            work();
            least = min(least, clock.elapsedMicroseconds);
          }
          return least;
        }

        final form = listedFormsOf(asked);
        expect(form(listed), '$asked/000123');
        var length = 0;
        final given = least(() {
          for (var i = 0; i < names; i++) {
            length += form(listed).length;
          }
        });
        final resolved = least(() {
          for (var i = 0; i < names; i++) {
            length += listingPath(asked).length;
          }
        });
        expect(length, isPositive);
        print('listed: $names names $given us, as many resolves $resolved us');
        expect(given, lessThan(resolved ~/ 2));
      },
      timeout: t(15),
    );

    test('a file that another program shortens while it is read ends with the '
        'bytes that were there, and no error', () async {
      final dir = await makeTempDir('os_seam_shortened_');
      addTearDown(() => dir.delete(recursive: true));
      final path = '${dir.path}${Platform.pathSeparator}object';
      final written = Uint8List.fromList(
        List<int>.generate(12 * 1024 * 1024, (i) => (i * 7 + 3) & 0xFF),
      );
      const kept = 1024 * 1024 + 5;
      final os = currentFileSystemOs();
      var shortened = 0;
      for (var turns = 0; turns < 16; turns++) {
        await File(path).writeAsBytes(written);
        final reading = os.readFile(path);
        for (var i = 0; i < turns; i++) {
          await eventLoopTurn();
        }
        final file = File(path).openSync(mode: FileMode.append);
        file
          ..truncateSync(kept)
          ..closeSync();
        final read = await reading;
        expect(read.length, inInclusiveRange(kept, written.length));
        expect(read, Uint8List.sublistView(written, 0, read.length));
        if (read.length < written.length) shortened++;
      }
      expect(shortened, isPositive, reason: 'no read met the shorter file');
    }, timeout: t(30));

    test(
      'iOS exclusion round-trips through the CFURL resource layer',
      () async {
        final dir = await makeTempDir('os_seam_ios_');
        addTearDown(() => dir.delete(recursive: true));
        final os = IosFileSystemOs();

        // Before: the system reports not-excluded.
        expect(await os.isExcludedFromBackup(dir.path), isFalse);

        // Set through CFURLSetResourcePropertyForKey, the modern
        // NSURLIsExcludedFromBackupKey face. The deprecated raw attribute
        // *name* com.apple.MobileBackup must never come back; iOS's exclusion
        // value is the string "com.apple.MobileBackup", stored under the
        // attribute named com.apple.metadata:com_apple_backup_excludeItem.
        expect(await os.excludeFromBackup(dir.path), isTrue);
        expect(
          await os.readRawAttribute(dir.path, 'com.apple.MobileBackup'),
          isNull,
        );

        // ...and the system's own resource layer reports it back.
        expect(await os.isExcludedFromBackup(dir.path), isTrue);
      },
      skip: !Platform.isMacOS
          ? 'CoreFoundation round-trip needs an Apple host'
          : false,
    );

    test('macOS exclusion is the same call: it writes the attribute Time '
        'Machine reads, and a folder beside it has none', () async {
      final dir = await makeTempDir('os_seam_macos_');
      addTearDown(() => dir.delete(recursive: true));
      final excluded = await Directory('${dir.path}/excluded').create();
      final control = await Directory('${dir.path}/control').create();
      final os = MacosFileSystemOs();

      expect(await os.excludeFromBackup(excluded.path), isTrue);

      expect(await os.isExcludedFromBackup(excluded.path), isTrue);
      expect(await os.isExcludedFromBackup(control.path), isFalse);
      Future<int> attribute(Directory folder) async => (await Process.run(
        'xattr',
        ['-p', 'com.apple.metadata:com_apple_backup_excludeItem', folder.path],
      )).exitCode;
      expect(await attribute(excluded), 0);
      expect(await attribute(control), isNot(0));
    }, skip: !Platform.isMacOS ? 'a macOS attribute' : false);

    test(
      'backup exclusion survives a full-prefix clear (the clearBucket '
      'path) — the bucket root keeps its attribute',
      () async {
        final dir = await makeTempDir('os_seam_clear_');
        addTearDown(() => dir.delete(recursive: true));
        final os = IosFileSystemOs();
        final backend = fileSystemBackendWithSeams(
          dir.path,
          excludeFromBackup: true,
          os: os,
        );
        addTearDown(backend.dispose);

        // First write applies the exclusion lazily.
        await backend.write('a/b', Uint8List.fromList([1]));
        expect(await os.isExcludedFromBackup(dir.path), isTrue);

        // Clearing everything must NOT delete the attributed root itself.
        await backend.deletePrefix('');
        expect(await backend.list(''), isEmpty);
        expect(
          await os.isExcludedFromBackup(dir.path),
          isTrue,
          reason: 'clear must never cost the bucket its backup exclusion',
        );

        // And the store still works after.
        await backend.write('c', Uint8List.fromList([2]));
        expect(await backend.read('c'), Uint8List.fromList([2]));
      },
      skip: !Platform.isMacOS
          ? 'CoreFoundation round-trip needs an Apple host'
          : false,
    );

    group('hardLink', () {
      late Directory dir;
      late FileSystemOs os;
      late String first;
      late String link;

      setUp(() async {
        dir = await makeTempDir('os_link_');
        addTearDown(() => dir.delete(recursive: true));
        os = currentFileSystemOs();
        first = '${dir.path}${Platform.pathSeparator}first';
        link = '${dir.path}${Platform.pathSeparator}link';
        await File(first).writeAsBytes([1, 2, 3]);
      });

      test('a link reads the same bytes as the first name', () async {
        await os.hardLink(first, link);
        expect(await File(link).readAsBytes(), Uint8List.fromList([1, 2, 3]));
      });

      test('after renameOver of a new file over the first name the link '
          'still reads the old bytes', () async {
        await os.hardLink(first, link);
        final next = '${dir.path}${Platform.pathSeparator}next';
        await File(next).writeAsBytes([9, 9]);
        await os.renameOver(next, first);
        expect(await File(first).readAsBytes(), Uint8List.fromList([9, 9]));
        expect(await File(link).readAsBytes(), Uint8List.fromList([1, 2, 3]));
      });

      test('after deleteFile of the first name the link still reads the '
          'bytes', () async {
        await os.hardLink(first, link);
        await os.deleteFile(first);
        expect(await File(first).exists(), isFalse);
        expect(await File(link).readAsBytes(), Uint8List.fromList([1, 2, 3]));
      });

      test('a missing source throws PathNotFoundException', () async {
        await expectLater(
          os.hardLink('${dir.path}${Platform.pathSeparator}none', link),
          throwsA(isA<PathNotFoundException>()),
        );
        expect(await File(link).exists(), isFalse);
      });

      test('deleting the link leaves the first name whole', () async {
        await os.hardLink(first, link);
        await os.deleteFile(link);
        expect(await File(link).exists(), isFalse);
        expect(await File(first).readAsBytes(), Uint8List.fromList([1, 2, 3]));
      });
    });

    group('holdOpen', () {
      late Directory dir;
      late FileSystemOs os;
      late String name;

      setUp(() async {
        dir = await makeTempDir('os_hold_');
        addTearDown(() => dir.delete(recursive: true));
        os = currentFileSystemOs();
        name = '${dir.path}${Platform.pathSeparator}name';
        await File(name).writeAsBytes([1, 2, 3]);
      });

      group('where a file has a path of its own', () {
        test('the path reads the file\'s bytes', () async {
          final held = (await os.holdOpen(name))!;
          addTearDown(held.close);
          expect(
            await File(held.path).readAsBytes(),
            Uint8List.fromList([1, 2, 3]),
          );
        });

        test('after renameOver the path reads the old bytes and the name '
            'the new ones', () async {
          final held = (await os.holdOpen(name))!;
          addTearDown(held.close);
          final next = '${dir.path}${Platform.pathSeparator}next';
          await File(next).writeAsBytes([9, 9]);
          await os.renameOver(next, name);
          expect(
            await File(held.path).readAsBytes(),
            Uint8List.fromList([1, 2, 3]),
          );
          expect(await File(name).readAsBytes(), Uint8List.fromList([9, 9]));
        });

        test('after deleteFile the path reads the old bytes', () async {
          final held = (await os.holdOpen(name))!;
          addTearDown(held.close);
          await os.deleteFile(name);
          expect(
            await File(held.path).readAsBytes(),
            Uint8List.fromList([1, 2, 3]),
          );
        });

        test(
          'two reads through the path each start at the first byte',
          () async {
            final held = (await os.holdOpen(name))!;
            addTearDown(held.close);
            final first = await File(held.path).readAsBytes();
            final second = await File(held.path).readAsBytes();
            expect(first, Uint8List.fromList([1, 2, 3]));
            expect(second, Uint8List.fromList([1, 2, 3]));
          },
        );

        test('after close opening the path throws, and a second close '
            'does nothing', () async {
          final held = (await os.holdOpen(name))!;
          await held.close();
          await expectLater(
            File(held.path).readAsBytes(),
            throwsA(isA<FileSystemException>()),
          );
          await held.close();
        });

        test('a missing file throws FileSystemException', () async {
          await expectLater(
            os.holdOpen('${dir.path}${Platform.pathSeparator}none'),
            throwsA(isA<FileSystemException>()),
          );
        });
      }, testOn: 'linux');

      group('where a file has no path of its own', () {
        test('an existing file answers null', () async {
          expect(await os.holdOpen(name), isNull);
        });
      }, testOn: 'mac-os || windows');
    });

    test('current() returns the implementation of this system', () {
      expect(currentFileSystemOs(), isA<FileSystemOs>());
    });

    test('an unclaimed system throws UnsupportedError at open and creates no '
        'file under the roots', () async {
      final base = await makeTempDir('cellar_unclaimed_');
      addTearDown(() => base.delete(recursive: true));
      final before = base.listSync();
      final cellar = Cellar(
        name: 'app',
        roots: StorageRoots(
          persistent: '${base.path}/support',
          purgeable: '${base.path}/cache',
        ),
        buckets: {'main': const BucketConfig()},
        defaultBucket: 'main',
      );

      await expectLater(
        onOperatingSystem('fuchsia', () => cellar.open()),
        throwsA(isA<UnsupportedError>()),
      );
      expect(base.listSync(), before);
    }, timeout: t(10));
  });
}
