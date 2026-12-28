/// The key locks of the filesystem backend on the real operating system: the
/// declaration, the suite over two instances, a wait, the lock files' names,
/// a system without locks, the fake disk's shared holds, and two isolates of
/// one process.
library;

import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:cellar/backend.dart'
    show BackendCapabilities, KeyLockSpace, WriteBusyError;
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:cellar/testing.dart'
    show CheckOutcome, KeyLocksConformance, KeyLocksStack;
import 'package:test/test.dart';

import '../../harness/in_memory_backend.dart';
import '../../harness/key_locks_run.dart';
import '../../harness/step_log.dart';
import '../../harness/temp_dir.dart';
import '../../harness/timeouts.dart';
import '../../harness/volatile_file_system.dart';

const _bound = Duration(seconds: 10);

/// Holds the exclusive key lock of `k` in an isolate of its own until the main
/// isolate sends it a message. [args] is the main isolate's port and the store.
Future<void> _holdInIsolate(List<Object> args) async {
  final ready = args[0] as SendPort;
  final dir = args[1] as String;
  final backend = FileSystemBackend(dir);
  final hold = await backend.capabilities.keyLocks!.take(
    'k',
    KeyLockSpace.change,
    exclusive: true,
    wait: false,
  );
  final control = ReceivePort();
  ready.send(control.sendPort);
  await control.first;
  await hold?.release();
  control.close();
}

void registerKeyLocksTests() {
  group('key locks on the filesystem', () {
    late Directory root;
    var counter = 0;

    setUp(() async => root = await makeTempDir('key_locks_'));
    tearDown(() async => root.delete(recursive: true));

    String freshStore() => '${root.path}/${counter++}';

    runKeyLocksBattery('FileSystemBackend', () {
      final dir = freshStore();
      return KeyLocksStack(
        backend: FileSystemBackend(dir),
        openSecond: () async => FileSystemBackend(dir),
      );
    });

    test('declares the key locks, and the none value and an in-memory store do '
        'not', () {
      expect(FileSystemBackend(freshStore()).capabilities.keyLocks, isNotNull);
      expect(const BackendCapabilities.none().keyLocks, isNull);
      expect(InMemoryBackend().capabilities.keyLocks, isNull);
    }, timeout: t(10));

    test('the suite passes every check as not applicable over a backend that '
        'offers none', () async {
      final suite = KeyLocksConformance(
        create: (_) => KeyLocksStack(
          backend: InMemoryBackend(),
          openSecond: () async => InMemoryBackend(),
        ),
      );
      for (final check in suite.checks) {
        expect(
          await check.run(),
          CheckOutcome.notApplicable,
          reason: check.name,
        );
      }
    }, timeout: t(10));

    test('a take that waits gives up after the lock wait with a WriteError for '
        'its key', () async {
      final dir = freshStore();
      final wait = const Duration(milliseconds: 200);
      final first = fileSystemBackendWithSeams(dir, lockWait: wait);
      final second = fileSystemBackendWithSeams(dir, lockWait: wait);
      addTearDown(() async {
        await first.dispose();
        await second.dispose();
      });
      final held = await first.capabilities.keyLocks!.take(
        'k',
        KeyLockSpace.change,
        exclusive: true,
        wait: false,
      );
      expect(held, isNotNull);
      await expectLater(
        second.capabilities.keyLocks!.take(
          'k',
          KeyLockSpace.change,
          exclusive: true,
          wait: true,
        ),
        throwsA(isA<WriteBusyError>()),
      );
      await held!.release();
    }, timeout: t(10));

    test('the lock files are the reserved folder\'s c and p names, one of '
        'sixteen each', () async {
      final dir = freshStore();
      final backend = FileSystemBackend(dir);
      addTearDown(backend.dispose);
      final change = await backend.capabilities.keyLocks!.take(
        'k',
        KeyLockSpace.change,
        exclusive: true,
        wait: false,
      );
      final pins = await backend.capabilities.keyLocks!.take(
        'k',
        KeyLockSpace.pins,
        exclusive: true,
        wait: false,
      );
      expect(change, isNotNull, reason: 'the spec lists the change names');
      expect(pins, isNotNull, reason: 'the spec lists the pins names');
      final names = [
        for (final entry in Directory('$dir/.cellar/locks').listSync())
          entry.uri.pathSegments.last,
      ];
      expect(
        names.where((n) => RegExp(r'^c[0-9a-f]$').hasMatch(n)),
        hasLength(1),
      );
      expect(
        names.where((n) => RegExp(r'^p[0-9a-f]$').hasMatch(n)),
        hasLength(1),
      );
      await change!.release();
      await pins!.release();
    }, timeout: t(10));

    test('where the system has no file locks, a hold holds nothing and the '
        'backend gives one notice', () async {
      final disk = VolatileFileSystem()..lockSupported = false;
      final notes = <String>[];
      final backend = fileSystemBackendWithSeams(
        '/store',
        os: disk,
        onNotice: (notice) => notes.add(notice.message),
      );
      final first = await backend.capabilities.keyLocks!.take(
        'k',
        KeyLockSpace.change,
        exclusive: true,
        wait: false,
      );
      final second = await backend.capabilities.keyLocks!.take(
        'k',
        KeyLockSpace.change,
        exclusive: true,
        wait: false,
      );
      expect(first!.holds, isFalse);
      expect(second!.holds, isFalse);
      expect(notes, hasLength(1));
      await first.release();
      await second.release();
    }, timeout: t(10));

    test('on the fake disk, shared holds run together and an exclusive one is '
        'alone', () async {
      final disk = VolatileFileSystem();
      const path = '/store/lock';
      final one = await disk.lockFile(path, wait: Duration.zero, shared: true);
      final two = await disk.lockFile(path, wait: Duration.zero, shared: true);
      await expectLater(
        disk.lockFile(path, wait: Duration.zero),
        throwsA(isA<FileSystemException>()),
      );
      await one.release();
      await two.release();
      final exclusive = await disk.lockFile(path, wait: Duration.zero);
      await expectLater(
        disk.lockFile(path, wait: Duration.zero, shared: true),
        throwsA(isA<FileSystemException>()),
      );
      await exclusive.release();
    }, timeout: t(10));

    test('an exclusive hold excludes a hold taken in another isolate of this '
        'process, until that isolate releases it', () async {
      final dir = freshStore();
      final ready = ReceivePort();
      final spawned = await Isolate.spawn(_holdInIsolate, [
        ready.sendPort,
        dir,
      ]);
      final control = (await ready.first.boundedStep(
        _bound,
        'the holder isolate reports its port',
      )) as SendPort;
      final here = FileSystemBackend(dir).capabilities.keyLocks!;
      expect(
        await here.take('k', KeyLockSpace.change, exclusive: true, wait: false),
        isNull,
        reason: 'the other isolate holds it',
      );
      expect(
        await here.take(
          'k',
          KeyLockSpace.change,
          exclusive: false,
          wait: false,
        ),
        isNull,
        reason: 'a shared take waits for the exclusive hold too',
      );
      control.send('release');
      final after = await here.take(
        'k',
        KeyLockSpace.change,
        exclusive: true,
        wait: true,
      );
      expect(after, isNotNull, reason: 'the released lock is granted');
      await after!.release();
      ready.close();
      spawned.kill();
    }, timeout: t(10));
  });
}
