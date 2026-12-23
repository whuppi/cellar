import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:cellar/src/backends/file_system/os/helper_isolate.dart';
import 'package:cellar/src/backends/file_system/os/platform/windows/windows_file_system_os.dart';
import 'package:test/test.dart';

final class _RecordingNativeIo implements NativeIo {
  _RecordingNativeIo(this.delegate);

  final NativeIo delegate;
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

void registerNativeIoTests() {
  test('native calls run off the caller isolate', () async {
    final io = _RecordingNativeIo(nativeIo);
    io.acquire();
    expect(await io.run(() => 42), 42);
    expect(io.isolates, hasLength(1));
    expect(io.isolates.single, isNot(io.caller));
    await io.release();
  });

  test('helper starts on first call and can be killed and restarted', () async {
    final io = _RecordingNativeIo(nativeIo);
    io.acquire();
    expect(await io.run(() => 1), 1);
    await io.killForTesting();
    await expectLater(io.run(() => 2), completion(2));
    await io.release();
  });

  test('two users share lifecycle and release the helper at zero', () async {
    final io = _RecordingNativeIo(nativeIo);
    io.acquire();
    io.acquire();
    expect(await io.run(() => 7), 7);
    await io.release();
    expect(io.users, 1);
    await io.release();
    expect(io.users, 0);
  });

  test(
    'Windows streamed reads keep one chunk in flight and close on cancel',
    () async {
      final io = _RecordingNativeIo(nativeIo);
      io.acquire();
      final file = File(
        '${Directory.systemTemp.path}${Platform.pathSeparator}native-io-stream',
      );
      await file.writeAsBytes(List<int>.filled(3 * 1024 * 1024, 7));
      addTearDown(() async {
        await file.delete();
        await io.release();
      });
      final stream = WindowsFileSystemOs(nativeIoPort: io).openRead(file.path);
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
      os: WindowsFileSystemOs(),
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
