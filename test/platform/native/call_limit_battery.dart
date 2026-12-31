/// The places for long file calls: at most so many run at a time, a short call
/// finds a thread beside them, and nothing that is paused or waits for another
/// call holds one.
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:cellar/src/backends/file_system/os/current_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/platform/linux/linux_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/platform/windows/windows_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/shared/dart_io/call_limit.dart';
import 'package:cellar/src/backends/file_system/os/shared/dart_io/dart_io_file_system_os.dart';
import 'package:cellar/src/foundation/event_loop/event_loop.dart';
import 'package:test/test.dart';

import '../../harness/host_win32_calls.dart';
import '../../harness/temp_dir.dart';
import '../../harness/timeouts.dart';

/// The host's port with its long calls under [limit]. No test here flushes, so
/// one class stands for every system but Windows.
DartIoFileSystemOs _portWith(CallLimit limit) => Platform.isWindows
    ? WindowsFileSystemOs(calls: hostWin32Calls(), longCalls: limit)
    : LinuxFileSystemOs(longCalls: limit);

Uint8List _filled(int length, int byte) =>
    Uint8List(length)..fillRange(0, length, byte);

Future<void> _turns([int count = 20]) async {
  for (var i = 0; i < count; i++) {
    await eventLoopTurn();
  }
}

/// The error a stream ends with, as text; null when it ends without one.
Future<String?> _errorOf(Stream<List<int>> stream) async {
  try {
    await stream.drain<void>();
    return null;
  } catch (error) {
    return '${error.runtimeType} $error';
  }
}

void registerCallLimitTests() {
  group('the places for long calls', () {
    late String root;
    setUp(() async {
      final folder = await makeTempDir('call_limit_');
      addTearDown(() => deleteTempDir(folder));
      root = folder.path.replaceAll(r'\', '/');
    });

    test('a head answers beside 40 writes the disk does not take', () async {
      final store = FileSystemBackend('$root/store');
      addTearDown(store.dispose);
      await store.write('k', Uint8List(10));

      // A write to a pipe that nobody reads holds its thread of dart:io, for
      // longer than any disk would.
      final pipes = [for (var i = 0; i < 40; i++) '$root/pipe$i'];
      final made = await Process.run('mkfifo', pipes);
      expect(made.exitCode, 0, reason: '${made.stderr}');
      final os = currentFileSystemOs();
      final writers = [for (final pipe in pipes) await os.openWrite(pipe)];
      const each = 1024 * 1024;
      final writes = [
        for (final writer in writers) writer.add(Uint8List(each)),
      ];

      Object? head;
      try {
        head = await store.head('k').timeout(const Duration(seconds: 2));
      } on TimeoutException {
        // Reported below, once the writes have ended.
      }
      final readers = await Process.start('sh', [
        '-c',
        r'n=$1; shift; for p; do head -c $n "$p" >/dev/null & done; wait',
        'sh',
        '$each',
        ...pipes,
      ]);
      await Future.wait(writes);
      await readers.exitCode;
      for (final writer in writers) {
        await writer.close();
      }
      expect(head, isNotNull, reason: 'the head waited for the writes');
    }, skip: Platform.isWindows || Platform.isIOS ? 'needs mkfifo' : null);

    test('nine paused readers do not stop a tenth', () async {
      final os = _portWith(CallLimit(longCallsAtOnce));
      await os.writeFile('$root/f', _filled(1024 * 1024, 7));
      final paused = <StreamSubscription<List<int>>>[];
      for (var i = 0; i < longCallsAtOnce + 1; i++) {
        final first = Completer<void>();
        late final StreamSubscription<List<int>> reader;
        reader = os.openRead('$root/f').listen((_) {
          reader.pause();
          first.complete();
        });
        paused.add(reader);
        await first.future;
      }
      var length = 0;
      await for (final piece in os.openRead('$root/f')) {
        length += piece.length;
      }
      expect(length, 1024 * 1024);
      for (final reader in paused) {
        await reader.cancel();
      }
    });

    test('a listing holds its place until its listener pauses', () async {
      final limit = CallLimit(1);
      final source = StreamController<FileSystemEntity>(sync: true);
      final os = _portWith(limit)
        ..listSourceForTesting = (_, {required recursive}) => source.stream;
      final names = <String>[];
      final listing = os
          .listFolder('/x', recursive: false)
          .listen((entry) => names.add(entry.path));
      addTearDown(listing.cancel);
      await _turns();
      source.add(File('/x/a'));
      var other = false;
      final waits = limit.run(() async => other = true);
      await _turns();
      expect(names, ['/x/a']);
      expect(other, isFalse, reason: 'the listing runs');
      listing.pause();
      await waits;
      expect(source.isPaused, isTrue);
      source.add(File('/x/b'));
      await _turns();
      expect(names, ['/x/a']);
      listing.resume();
      unawaited(source.close());
      await listing.asFuture<void>();
      expect(names, ['/x/a', '/x/b']);
      await limit.run(() async {});
    });

    test('a listing whose names are worked on one by one loses none', () async {
      final limit = CallLimit(1);
      final os = _portWith(limit);
      for (var i = 0; i < 300; i++) {
        File('$root/n$i').writeAsBytesSync(const []);
      }
      final names = <String>[];
      // The body waits for a place at every name.
      await for (final entry in os.listFolder(root, recursive: false)) {
        names.add(entry.path.split('/').last);
        await limit.run(() async {});
      }
      expect(names.toSet(), {for (var i = 0; i < 300; i++) 'n$i'});
      expect(names, hasLength(300));
    });

    test('a listing cancelled while it waits for a place takes none', () async {
      final limit = CallLimit(1);
      final os = _portWith(limit);
      final held = Completer<void>();
      final holder = limit.run(() => held.future);
      final listing = os.listFolder(root, recursive: false).listen((_) {});
      await _turns();
      await listing.cancel();
      held.complete();
      await holder;
      await limit.run(() async {});
    });

    test('with one place, calls that need each other all end', () async {
      final os = _portWith(CallLimit(1));
      final body = _filled(3 * directLength, 5);
      await os.createFolder('$root/from/deep');
      await os.createFolder('$root/to');
      for (var i = 0; i < 5; i++) {
        await os.writeFile('$root/from/$i', body);
        await os.writeFile('$root/from/deep/$i', body);
      }
      // A copy inside a listing.
      await for (final entry in os.listFolder('$root/from', recursive: true)) {
        if (!entry.isFile) continue;
        final name = entry.path.substring(root.length + 6).replaceAll('/', '_');
        await os.copyFile(entry.path, '$root/to/$name');
      }
      // A listing and a recursive delete inside a listing.
      await for (final entry in os.listFolder(root, recursive: false)) {
        if (!entry.path.endsWith('/from')) continue;
        await os.listFolder(entry.path, recursive: true).drain<void>();
        await os.deleteFolder(entry.path, recursive: true);
      }
      expect(Directory('$root/from').existsSync(), isFalse);
      // Streams that write what they read, more than there are places.
      await Future.wait([
        for (var i = 0; i < 5; i++)
          () async {
            final sink = await os.openWrite('$root/copy$i');
            await for (final piece in os.openRead('$root/to/$i')) {
              await sink.add(piece);
            }
            await sink.close();
          }(),
      ]);
      for (var i = 0; i < 5; i++) {
        expect(await os.readFile('$root/copy$i'), body);
        expect(
          await os.readFileRange('$root/to/deep_$i', start: 1, length: 1 << 30),
          body.sublist(1),
        );
      }
    }, timeout: t(10));

    test('places are given in order, and no more than there are', () async {
      final limit = CallLimit(2);
      final began = <int>[];
      final ends = [for (var i = 0; i < 5; i++) Completer<void>()];
      final calls = [
        for (var i = 0; i < 5; i++)
          limit.run(() {
            began.add(i);
            return ends[i].future;
          }),
      ];
      await _turns();
      expect(began, [0, 1]);
      ends[1].completeError(StateError('one'));
      await expectLater(calls[1], throwsStateError);
      await _turns();
      expect(began, [0, 1, 2], reason: 'a failed call gives its place back');
      ends[0].complete();
      ends[2].complete();
      await _turns();
      expect(began, [0, 1, 2, 3, 4]);
      ends[3].complete();
      ends[4].complete();
      await Future.wait([calls[0], calls[2], calls[3], calls[4]]);
    });

    test('the close of a written file waits for a place', () async {
      final limit = CallLimit(1);
      final writer = await _portWith(limit).openWrite('$root/w');
      await writer.add(Uint8List(3));
      final held = Completer<void>();
      final holder = limit.run(() => held.future);
      var closed = false;
      final close = writer.close().then((_) => closed = true);
      // Ten looks at the file take a thread of dart:io each, as the close would.
      for (var i = 0; i < 10; i++) {
        await File('$root/w').length();
      }
      expect(closed, isFalse);
      held.complete();
      await Future.wait([holder, close]);
      expect(File('$root/w').lengthSync(), 3);
    });

    test('a call takes a place when it moves more than a slice', () async {
      final limit = CallLimit(1);
      final held = Completer<void>();
      final holder = limit.run(() => held.future);
      var long = false;
      expect(await limit.runMoving(directLength, () async => 1), 1);
      final waits = limit.runMoving(directLength + 1, () async => long = true);
      await _turns();
      expect(long, isFalse);
      held.complete();
      await Future.wait([holder, waits]);
      expect(long, isTrue);
    });
  });

  // Windows reads a stream through its own calls, on the helper isolate.
  group('a stream of a file', () {
    late String root;
    late CallLimit limit;
    late FileSystemOs os;
    setUp(() async {
      final folder = await makeTempDir('piece_reads_');
      addTearDown(() => deleteTempDir(folder));
      root = folder.path;
      limit = CallLimit(1);
      os = LinuxFileSystemOs(longCalls: limit);
    });

    test('reads one piece ahead of a listener that pauses, no more', () async {
      final file = File('$root/f')..writeAsBytesSync(_filled(1 << 20, 1));
      final first = Completer<void>();
      final done = Completer<void>();
      final pieces = <List<int>>[];
      late final StreamSubscription<List<int>> reader;
      reader = os.openRead(file.path).listen((piece) {
        pieces.add(piece);
        if (first.isCompleted) return;
        reader.pause();
        first.complete();
      }, onDone: done.complete);
      addTearDown(reader.cancel);
      await first.future;
      // Whatever it reads while it is paused, it has read by now.
      for (var i = 0; i < 50; i++) {
        await limit.run(() => file.length());
      }
      file.openSync(mode: FileMode.append)
        ..setPositionSync(0)
        ..writeFromSync(_filled(1 << 20, 2))
        ..closeSync();
      reader.resume();
      await done.future;
      expect(pieces.fold<int>(0, (sum, piece) => sum + piece.length), 1 << 20);
      expect(pieces.first.first, 1);
      expect(pieces.skip(2).expand((piece) => piece).toSet(), {2});
    });

    test('a cancel ends at once while the read waits for a place', () async {
      final file = File('$root/f')..writeAsBytesSync(_filled(1 << 20, 1));
      final held = Completer<void>();
      final holder = limit.run(() => held.future);
      final reader = os.openRead(file.path).listen((_) {});
      for (var i = 0; i < 5; i++) {
        await file.length();
      }
      await reader.cancel();
      held.complete();
      await holder;
      expect(await limit.run(() async => 'free'), 'free');
    });

    test('fails as the stream of dart:io does', () async {
      for (final path in ['$root/none', '$root/none/f', root]) {
        final theirs = await _errorOf(File(path).openRead());
        expect(theirs, isNotNull);
        expect(await _errorOf(os.openRead(path)), theirs);
      }
      File('$root/empty').writeAsBytesSync(const []);
      expect(await os.openRead('$root/empty').toList(), isEmpty);
    });
  });
}
