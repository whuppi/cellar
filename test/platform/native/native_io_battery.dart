import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:cellar/backend.dart' show WriteError;
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/helper_isolate.dart';
import 'package:cellar/src/backends/file_system/os/platform/linux/linux_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/platform/macos/macos_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/platform/windows/win32_ffi_calls.dart';
import 'package:cellar/src/backends/file_system/os/platform/windows/windows_file_system_os.dart';
import 'package:test/test.dart';

import '../../harness/host_win32_calls.dart';
import '../../harness/step_log.dart';
import '../../harness/temp_dir.dart';
import '../../harness/timeouts.dart';

final class _RecordingHelperIsolate implements HelperIsolate {
  _RecordingHelperIsolate(this.delegate);

  final HelperIsolate delegate;
  final caller = Isolate.current.debugName;
  final isolates = <String?>[];
  var users = 0;

  @override
  void acquire() {
    users++;
    delegate.acquire();
  }

  @override
  Future<void> release() async {
    users--;
    await delegate.release();
  }

  @override
  Future<void> killForTesting() => delegate.killForTesting();

  @override
  Future<R> run<R>(R Function() call) async {
    final result = await delegate.run(
      () => (Isolate.current.debugName, call()),
    );
    isolates.add(result.$1);
    return result.$2;
  }
}

/// The shared helper, which dies in the next call once [dies] is set.
final class _DyingHelper implements HelperIsolate {
  bool dies = false;

  @override
  void acquire() => helperIsolate.acquire();

  @override
  Future<void> release() => helperIsolate.release();

  @override
  Future<void> killForTesting() => helperIsolate.killForTesting();

  @override
  Future<R> run<R>(R Function() call) {
    if (!dies) return helperIsolate.run(call);
    dies = false;
    return helperIsolate.run<R>(Isolate.exit);
  }
}

FileSystemOs _portOn(HelperIsolate helper) => Platform.isWindows
    ? WindowsFileSystemOs(calls: Win32FfiCalls(helperIsolate: helper))
    : Platform.isMacOS
    ? MacosFileSystemOs(helperIsolate: helper)
    : LinuxFileSystemOs(helperIsolate: helper);

Future<void> _writeAndLeave(String root) =>
    FileSystemBackend(root).write('k', Uint8List.fromList([1, 2]));

void registerHelperIsolateTests() {
  test('native calls run off the caller isolate', () async {
    final io = _RecordingHelperIsolate(helperIsolate);
    io.acquire();
    expect(await io.run(() => 42), 42);
    expect(io.isolates, hasLength(1));
    expect(io.isolates.single, isNot(io.caller));
    await io.release();
  });

  test('helper starts on first call and can be killed and restarted', () async {
    final io = _RecordingHelperIsolate(helperIsolate);
    io.acquire();
    expect(await io.run(() => 1), 1);
    await io.killForTesting();
    await expectLater(io.run(() => 2), completion(2));
    await io.release();
  });

  test(
    'a helper that dies in the middle of a call fails the call that waits',
    () async {
      helperIsolate.acquire();
      await expectLater(
        helperIsolate.run<void>(Isolate.exit),
        throwsA(isA<HelperEnded>()),
      );
      await helperIsolate.release();
    },
  );

  test('a helper that dies under a flush fails the write with a WriteError, '
      'and the next write succeeds', () async {
    final root = await makeTempDir('dying_helper_');
    addTearDown(() => deleteTempDir(root));
    final helper = _DyingHelper();
    final backend = fileSystemBackendWithSeams(root.path, os: _portOn(helper));
    addTearDown(backend.dispose);
    await backend.write('k', Uint8List.fromList([1]));
    helper.dies = true;
    await expectLater(
      backend.write('k', Uint8List.fromList([2])),
      throwsA(
        isA<WriteError>().having((e) => e.cause, 'cause', isA<HelperEnded>()),
      ),
    );
    expect(helper.dies, isFalse, reason: 'the write reached the helper');
    expect(await backend.read('k'), [1]);
    await backend.write('k', Uint8List.fromList([3]));
    expect(await backend.read('k'), [3]);
  });

  test('two users share lifecycle and release the helper at zero', () async {
    final io = _RecordingHelperIsolate(helperIsolate);
    io.acquire();
    io.acquire();
    expect(await io.run(() => 7), 7);
    await io.release();
    expect(io.users, 1);
    await io.release();
    expect(io.users, 0);
  });

  test('each chunk of a stream is in its file before the next is asked for, in '
      'a write and in a handle', () async {
    final root = await makeTempDir('chunk_by_chunk_');
    addTearDown(() => root.delete(recursive: true));
    final backend = FileSystemBackend(root.path);
    addTearDown(backend.dispose);
    const chunk = 100 * 1024;

    // The source fills one buffer again and again, and notes before each chunk
    // the size of the largest file there is: the one being filled.
    Stream<List<int>> source(List<int> sizes) async* {
      final buffer = Uint8List(chunk);
      for (var i = 0; i < 5; i++) {
        var largest = 0;
        for (final entry in root.listSync(recursive: true)) {
          if (entry is File) largest = max(largest, entry.lengthSync());
        }
        sizes.add(largest);
        buffer.fillRange(0, chunk, i + 1);
        yield buffer;
      }
    }

    final whole = [for (var i = 0; i < 5; i++) ...List.filled(chunk, i + 1)];
    final handled = <int>[];
    final handle = await backend.capabilities.materializer!.materializeStream(
      source(handled),
      key: 'h',
    );
    expect(File.fromUri(handle.uri).readAsBytesSync(), whole);
    await handle.dispose();
    final written = <int>[];
    await backend.writeStream('k', source(written));
    expect(await backend.read('k'), whole);
    // The first look may find a small file of cellar's own.
    for (final sizes in [handled, written]) {
      expect(sizes.skip(1), [for (var i = 1; i < 5; i++) i * chunk]);
    }
  }, timeout: t(20));

  test('a program that never disposes its Cellar ends', () async {
    final root = await makeTempDir('never_disposed_');
    addTearDown(() => root.delete(recursive: true));
    final config = await Isolate.packageConfig;
    final process = await Process.start(Platform.resolvedExecutable, [
      '--packages=${config!.toFilePath()}',
      '${Directory.current.path}/test/harness/never_disposed.dart',
      root.path,
    ]);
    addTearDown(() => process.kill(ProcessSignal.sigkill));
    final said = process.stdout.transform(utf8.decoder).join();
    final failed = process.stderr.transform(utf8.decoder).join();
    final code = await process.exitCode.boundedStep(
      const Duration(seconds: 40),
      'the program ends by itself',
    );
    expect(code, 0, reason: await failed);
    expect((await said).trim(), 'written 4');
  }, timeout: t(60));

  test('an isolate that never disposes its backend ends', () async {
    final root = await makeTempDir('never_disposed_');
    addTearDown(() async {
      try {
        await root.delete(recursive: true);
      } on FileSystemException {
        // The isolate gave its lock file up without closing it: the system
        // closes it when the memory of the isolate is collected, and Windows
        // deletes no open file before that.
      }
    });
    final ended = ReceivePort();
    addTearDown(ended.close);
    await Isolate.spawn(
      _writeAndLeave,
      root.path,
      onExit: ended.sendPort,
      errorsAreFatal: true,
    );
    await ended.first.boundedStep(
      const Duration(seconds: 20),
      'the isolate ends by itself',
    );
    expect(File('${root.path}/k').readAsBytesSync(), [1, 2]);
  }, timeout: t(40));

  test(
    'Windows streamed reads keep one chunk in flight and close on cancel',
    () async {
      final io = _RecordingHelperIsolate(helperIsolate);
      io.acquire();
      final file = File(
        '${Directory.systemTemp.path}${Platform.pathSeparator}native-io-stream',
      );
      await file.writeAsBytes(List<int>.filled(3 * 1024 * 1024, 7));
      addTearDown(() async {
        await file.delete();
        await io.release();
      });
      final stream = WindowsFileSystemOs(
        calls: Win32FfiCalls(helperIsolate: io),
      ).openRead(file.path);
      late StreamSubscription<List<int>> subscription;
      final first = Completer<void>();
      subscription = stream.listen((_) async {
        await subscription.cancel();
        first.complete();
      });
      await first.future;
      expect(io.isolates.length, 3);
    },
    skip: !Platform.isWindows ? 'Windows streamed read' : false,
  );

  test('a stream keeps the helper after its backend is disposed', () async {
    final root = await Directory.systemTemp.createTemp('native-io-backend-');
    final backend = fileSystemBackendWithSeams(
      root.path,
      os: WindowsFileSystemOs(calls: hostWin32Calls()),
    );
    final bytes = List<int>.generate(3 * 1024 * 1024, (i) => i & 0xff);
    await backend.write('stream', Uint8List.fromList(bytes));
    final iterator = StreamIterator(backend.readStream('stream'));
    expect(await iterator.moveNext(), isTrue);
    await backend.dispose();
    final out = <int>[...iterator.current];
    while (await iterator.moveNext()) {
      out.addAll(iterator.current);
    }
    await iterator.cancel();
    expect(out, bytes);
    await root.delete(recursive: true);
  }, skip: !Platform.isWindows ? 'Windows streamed read' : false);
}
