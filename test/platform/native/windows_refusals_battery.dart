// vm-only: the Windows refusals of the native port, against a handle another
// program holds through kernel32. The whole group is skipped where that
// cannot be held. Every time in these tests is real time.
//
// Tear-down order: the folder is deleted by a tear-down registered in setUp,
// before any test runs, so it runs last. Every hold and timer a test makes is
// released or cancelled by a tear-down registered later, so it runs first.
import 'dart:io';
import 'dart:typed_data';

import 'package:cellar/cellar.dart';
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:cellar/src/backends/file_system/os/platform/windows/win32_numbers.dart';
import 'package:cellar/src/backends/file_system/os/platform/windows/windows_file_system_os.dart';
import 'package:cellar/src/rules/reserved_key_names.dart' show tombstoneSuffix;
import 'package:test/test.dart';

import '../../harness/file_of.dart';
import '../../harness/host_win32_calls.dart';
import '../../harness/temp_dir.dart';
import 'cellar_at_path.dart';
import 'win32_ffi/windows_hold.dart';

/// The Win32 code of [error], or null when it is not a file error.
int? _codeOf(Object? error) =>
    error is FileSystemException ? error.osError?.errorCode : null;

/// The cause of a [ReadError] or a [WriteError], or null for any other error.
Object? _causeOf(Object? error) => switch (error) {
  ReadError(:final cause) => cause,
  WriteError(:final cause) => cause,
  _ => null,
};

/// Ten bytes of 9, a new value for a key that already holds [_bytesOf].
Uint8List _freshBytes() => Uint8List.fromList(List<int>.filled(10, 9));

/// What an error is, in one line: its type, and the code of its cause or of
/// itself, or "no error".
String _describe(Object? error) => error == null
    ? 'no error'
    : '${error.runtimeType} code=${_codeOf(_causeOf(error)) ?? _codeOf(error)}';

/// The bytes of a file of [length] bytes, a pattern that repeats.
Uint8List _bytesOf(int length) =>
    Uint8List.fromList(List<int>.generate(length, (i) => i % 251));

/// How long [body] took, and the error it threw, if any.
Future<(Duration, Object?)> _timedError(Future<void> Function() body) async {
  final start = DateTime.now();
  try {
    await body();
    return (DateTime.now().difference(start), null);
  } on Object catch (error) {
    return (DateTime.now().difference(start), error);
  }
}

/// A cellar over [folder] whose bucket `cache` evicts past 12 bytes, and the
/// errors its pass reports.
Future<(Cellar, List<Object>)> _openEviction(String folder) async {
  final errors = <Object>[];
  final cellar = cellarAtPath(
    folder,
    name: 'handles',
    buckets: {
      'cache': const BucketConfig(
        lifecycle: Lifecycle(maxBytes: 12, runInterval: Duration(days: 30)),
      ),
    },
    defaultBucket: 'cache',
    onLifecycleError: (failure) => errors.add(failure.error),
  );
  await cellar.open();
  return (cellar, errors);
}

void registerWindowsRefusalTests() {
  group('Windows refusals', () {
    late Directory dir;
    late WindowsFileSystemOs port;

    setUp(() async {
      dir = await makeTempDir('win_refusals_');
      addTearDown(() => dir.delete(recursive: true));
      port = WindowsFileSystemOs(calls: hostWin32Calls());
    });

    /// A file of [length] bytes at [name] in the test folder.
    String fileNamed(String name, {int length = 10}) {
      final path = '${dir.path}/$name';
      File(path).writeAsBytesSync(_bytesOf(length));
      return path;
    }

    /// Holds [path] with no sharing, and releases the hold at tear-down.
    Hold holdFile(String path) {
      final hold = holdSharingNothing(path);
      addTearDown(hold.release);
      return hold;
    }

    test(
      'W0: a handle that shares nothing refuses a read open with code 32',
      () {
        final path = fileNamed('w0');
        holdFile(path);
        expect(
          () => File(path).openSync(),
          throwsA(
            isA<FileSystemException>().having(
              (e) => e.osError?.errorCode,
              'code',
              windowsSharingViolation,
            ),
          ),
        );
      },
    );

    test(
      'W1: held 200 ms, each read, the stream, the flush, a rename and a '
      'delete succeed after the release; a hard link does not wait',
      () async {
        final ops = <String, Future<void> Function(String)>{
          'readFile': (p) async => port.readFile(p),
          'readFilePrefix': (p) async => port.readFilePrefix(p, max: 3),
          'readFileRange': (p) async =>
              port.readFileRange(p, start: 1, length: 2),
          'openRead': (p) async => port.openRead(p).drain<void>(),
          'flush': (p) => port.flush(
            files: [p],
            folders: const [],
            level: Durability.strict,
          ),
          'renameOver': (p) => port.renameOver(p, '$p.renamed'),
          'deleteFile': (p) => port.deleteFile(p),
        };
        for (final entry in ops.entries) {
          final path = fileNamed('w1-${entry.key}');
          final hold = holdFile(path);
          final timer = hold.releaseAfter(const Duration(milliseconds: 200));
          addTearDown(timer.cancel);
          final (took, error) = await _timedError(() => entry.value(path));
          expect(error, isNull, reason: entry.key);
          expect(
            took,
            greaterThanOrEqualTo(const Duration(milliseconds: 150)),
            reason: entry.key,
          );
          expect(took, lessThan(const Duration(seconds: 1)), reason: entry.key);
        }

        final source = fileNamed('w1-link');
        holdFile(source);
        await port.hardLink(source, '${dir.path}/w1-link.alias');
        expect(File('${dir.path}/w1-link.alias').existsSync(), isTrue);
      },
    );

    test('W2: held 1,500 ms, each read, the stream and the flush throw code 32 '
        'after 900 to 1,900 ms; a rename and a delete throw 32 or 5', () async {
      final ops = <String, (Future<void> Function(String), Set<int>)>{
        'readFile': ((p) async => port.readFile(p), {windowsSharingViolation}),
        'readFilePrefix': (
          (p) async => port.readFilePrefix(p, max: 3),
          {windowsSharingViolation},
        ),
        'readFileRange': (
          (p) async => port.readFileRange(p, start: 1, length: 2),
          {windowsSharingViolation},
        ),
        'openRead': (
          (p) async => port.openRead(p).drain<void>(),
          {windowsSharingViolation},
        ),
        'flush': (
          (p) => port.flush(
            files: [p],
            folders: const [],
            level: Durability.strict,
          ),
          {windowsSharingViolation},
        ),
        'renameOver': (
          (p) => port.renameOver(p, '$p.renamed'),
          {windowsSharingViolation, windowsAccessDenied},
        ),
        'deleteFile': (
          (p) => port.deleteFile(p),
          {windowsSharingViolation, windowsAccessDenied},
        ),
      };
      // One file and one hold per operation, all taken before any call, all
      // released together 1.5 s later, so the whole test takes about that long.
      final cases = [for (final entry in ops.entries) entry];
      final paths = <String>[];
      for (final entry in cases) {
        final path = fileNamed('w2-${entry.key}');
        paths.add(path);
        final hold = holdFile(path);
        final timer = hold.releaseAfter(const Duration(milliseconds: 1500));
        addTearDown(timer.cancel);
      }
      // Each call is timed from its own start.
      final timings = await Future.wait([
        for (var i = 0; i < cases.length; i++)
          _timedError(() => cases[i].value.$1(paths[i])),
      ]);
      for (var i = 0; i < cases.length; i++) {
        final name = cases[i].key;
        final (took, error) = timings[i];
        expect(error, isA<FileSystemException>(), reason: name);
        expect(cases[i].value.$2, contains(_codeOf(error)), reason: name);
        expect(
          took,
          greaterThanOrEqualTo(const Duration(milliseconds: 900)),
          reason: name,
        );
        expect(
          took,
          lessThan(const Duration(milliseconds: 1900)),
          reason: name,
        );
      }
    });

    test(
      'W3: a body held 1,500 ms: read throws a ReadError whose cause has code '
      '32, and the object is still there; a sidecar held the same: head throws '
      'a ReadError, never null, and nothing is ObjectNotFoundError',
      () async {
        final backend = FileSystemBackend(dir.path);
        addTearDown(backend.dispose);
        await backend.write('k', _bytesOf(10));

        final body = holdFile('${dir.path}/k');
        final bodyTimer = body.releaseAfter(const Duration(milliseconds: 1500));
        addTearDown(bodyTimer.cancel);
        final read = await _timedError(() async {
          await backend.read('k');
        });
        expect(read.$2, isA<ReadError>());
        expect(_codeOf(_causeOf(read.$2)), windowsSharingViolation);
        expect(await backend.head('k'), isNotNull);

        final sidecar = holdFile('${dir.path}/k.meta.json');
        final sidecarTimer = sidecar.releaseAfter(
          const Duration(milliseconds: 1500),
        );
        addTearDown(sidecarTimer.cancel);
        final head = await _timedError(() async {
          await backend.head('k');
        });
        expect(head.$2, isA<ReadError>());
        expect(head.$2, isNot(isA<ObjectNotFoundError>()));
      },
    );

    test('W4: a file that Everyone may not read makes readFile throw code 5 in '
        'under 300 ms', () async {
      final path = fileNamed('w4');
      final granted = await Process.run('icacls', [
        path,
        '/deny',
        '*S-1-1-0:(R)',
      ]);
      expect(granted.exitCode, 0, reason: '${granted.stderr}');
      addTearDown(() => Process.run('icacls', [path, '/remove:d', '*S-1-1-0']));
      final (took, error) = await _timedError(() => port.readFile(path));
      expect(_codeOf(error), windowsAccessDenied);
      expect(took, lessThan(const Duration(milliseconds: 300)));
    });

    test(
      'W5: readFile of a folder throws code 336 in under 300 ms; a read of a '
      'key that is a folder of objects throws ObjectNotFoundError in under '
      '300 ms',
      () async {
        final folder = await _timedError(() => port.readFile(dir.path));
        expect(_codeOf(folder.$2), windowsDirectoryNotSupported);
        expect(folder.$1, lessThan(const Duration(milliseconds: 300)));

        final backend = FileSystemBackend(dir.path);
        addTearDown(backend.dispose);
        await backend.write('a/b', _bytesOf(10));
        final key = await _timedError(() async {
          await backend.read('a');
        });
        expect(key.$2, isA<ObjectNotFoundError>());
        expect(key.$1, lessThan(const Duration(milliseconds: 300)));
      },
    );

    test(
      'W6: an empty file reads as 0 bytes; a file of 65,536 and of 200,000 '
      'bytes reads whole and as a stream, equal to what was written; a range '
      'past the end is empty; a prefix longer than the file is the file',
      () async {
        final empty = fileNamed('w6-empty', length: 0);
        expect(await port.readFile(empty), isEmpty);
        for (final length in [65536, 200000]) {
          final path = fileNamed('w6-$length', length: length);
          final written = _bytesOf(length);
          expect(await port.readFile(path), written);
          final streamed = await port
              .openRead(path)
              .fold<List<int>>(<int>[], (all, chunk) => all..addAll(chunk));
          expect(streamed, written);
        }
        final short = fileNamed('w6-short');
        expect(await port.readFileRange(short, start: 100, length: 5), isEmpty);
        expect(await port.readFilePrefix(short, max: 1000), _bytesOf(10));
      },
    );

    test('W7: a file written by dart:io reads back through a `/` path, and '
        'through a path over 300 characters', () async {
      Directory('${dir.path}/sub').createSync();
      File('${dir.path}/sub/w7.bin').writeAsBytesSync(_bytesOf(10));
      expect(await port.readFile('${dir.path}/sub/w7.bin'), _bytesOf(10));

      final deep = [dir.path, for (var i = 0; i < 3; i++) 'd' * 100].join('/');
      Directory(deep).createSync(recursive: true);
      final long = File('$deep/w7-long.bin')..writeAsBytesSync(_bytesOf(10));
      expect(long.path.length, greaterThan(300));
      expect(await port.readFile(long.path), _bytesOf(10));
    });

    test('W7b: the same file through the \\\\localhost form of its drive, and '
        'through a relative path; a path with a `.` added reads it without the '
        'dot', () async {
      Directory('${dir.path}/sub').createSync();
      File('${dir.path}/sub/w7.bin').writeAsBytesSync(_bytesOf(10));

      final drive = dir.path[0];
      final unc = '\\\\localhost\\$drive\$${dir.path.substring(2)}';
      if (!Directory(unc).existsSync()) {
        markTestSkipped('the administrative share $drive\$ is not here');
        return;
      }
      expect(await port.readFile('$unc/sub/w7.bin'), _bytesOf(10));

      final original = Directory.current;
      addTearDown(() => Directory.current = original);
      if (Directory.current.path[0] != dir.path[0]) {
        markTestSkipped('the temp folder is on another drive');
        return;
      }
      Directory.current = dir.path;
      expect(await port.readFile('sub/w7.bin'), _bytesOf(10));
      Directory.current = original;

      expect(await port.readFile('${dir.path}/sub/w7.bin.'), _bytesOf(10));
    });

    test('W8: a key materialized while a dart:io handle holds its file: the delete '
        'returns without error, the key is gone, the handle reads the old bytes, a '
        'new write of the key succeeds while the handle is held, and no tombstone '
        'is left once the handle is closed and a sweep has run', () async {
      final backend = FileSystemBackend(dir.path);
      addTearDown(backend.dispose);
      final old = _bytesOf(10);
      await backend.write('k', old);
      final handle = await backend.capabilities.materializer!.materialize('k');
      var handleDisposed = false;
      addTearDown(() async {
        if (!handleDisposed) await handle.dispose();
      });
      final io = File(fileOf(handle).path).openSync();
      var ioClosed = false;
      addTearDown(() {
        if (!ioClosed) io.closeSync();
      });

      final (took, error) = await _timedError(() => backend.delete('k'));
      print('W8: delete took ${took.inMilliseconds} ms, ${_describe(error)}');
      expect(error, isNull);
      expect(await backend.head('k'), isNull);
      final keys = [await for (final entry in backend.walk('')) entry.key];
      expect(keys, isNot(contains('k')));
      io.setPositionSync(0);
      expect(io.readSync(old.length), old);

      await backend.write('k', _freshBytes());
      io.setPositionSync(0);
      expect(io.readSync(old.length), old);

      io.closeSync();
      ioClosed = true;
      await handle.dispose();
      handleDisposed = true;
      await backend.capabilities.leftovers!.sweep();
      final tombstones = [
        for (final file in dir.listSync(recursive: true))
          if (file.path.contains(tombstoneSuffix)) file.path,
      ];
      expect(tombstones, isEmpty);
    });

    test('W8b: the same with the handle on the link opened without delete sharing: '
        'the delete and the write return without error, and the handle still reads '
        'the old bytes', () async {
      final backend = FileSystemBackend(dir.path);
      addTearDown(backend.dispose);
      final old = _bytesOf(10);
      await backend.write('k', old);
      final handle = await backend.capabilities.materializer!.materialize('k');
      addTearDown(handle.dispose);
      final linkPath = fileOf(handle).path;
      final held = holdWithoutDelete(linkPath);
      addTearDown(held.release);

      final (took, error) = await _timedError(() => backend.delete('k'));
      final (writeTook, writeError) = await _timedError(
        () => backend.write('k', _freshBytes()),
      );
      print(
        'W8b: delete took ${took.inMilliseconds} ms, ${_describe(error)}; '
        'write took ${writeTook.inMilliseconds} ms, ${_describe(writeError)}',
      );
      expect(error, isNull);
      expect(writeError, isNull);
      expect(await File(linkPath).readAsBytes(), old);
    });

    test('W9: the eviction of old, its sidecar held 200 ms: old is evicted and '
        'no error is reported', () async {
      final (cellar, errors) = await _openEviction(dir.path);
      addTearDown(cellar.disposeWithBackends);
      await cellar.write('old', _bytesOf(10));
      File('${dir.path}/cache/old').setLastModifiedSync(DateTime.utc(2020));
      await cellar.write('new', _bytesOf(10));
      final sidecar = holdFile('${dir.path}/cache/old.meta.json');
      final timer = sidecar.releaseAfter(const Duration(milliseconds: 200));
      addTearDown(timer.cancel);

      await cellar.runLifecycle();

      expect(await cellar.listKeys(''), ['new']);
      expect(errors, isEmpty);
    });

    test('W9: the same, the sidecar held 2 s: old is kept and one error whose '
        'cause has code 32 is reported', () async {
      final (cellar, errors) = await _openEviction(dir.path);
      addTearDown(cellar.disposeWithBackends);
      await cellar.write('old', _bytesOf(10));
      File('${dir.path}/cache/old').setLastModifiedSync(DateTime.utc(2020));
      await cellar.write('new', _bytesOf(10));
      // Released at tear-down, after the pass has returned: the pass meets the
      // refusal for as long as it runs.
      holdFile('${dir.path}/cache/old.meta.json');

      await cellar.runLifecycle();

      expect(await cellar.listKeys(''), ['old']);
      expect(errors, hasLength(1));
      expect(_codeOf(_causeOf(errors.single)), windowsSharingViolation);
    });
  }, skip: windowsHoldsAvailable() ? false : 'needs kernel32.dll');
}
