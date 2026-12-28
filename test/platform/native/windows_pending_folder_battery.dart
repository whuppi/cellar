/// A folder that Windows has marked for deletion while another handle has it
/// open: its name stays until the last handle is closed, no name can be made in
/// it or in its place, and a look at it is answered with access denied, as a
/// folder that this process may not use is.
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:cellar/backend.dart' show WriteError;
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:cellar/src/backends/file_system/os/current_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/platform/windows/retry_while_shared.dart';
import 'package:test/test.dart';

import '../../harness/temp_dir.dart';
import '../../harness/timeouts.dart';
import 'win32_ffi/windows_hold.dart';
import 'win32_ffi/windows_privilege.dart';

final Uint8List _one = Uint8List.fromList([1]);

const _denied = FileSystemException('denied', 'x', OSError('denied', 5));

Future<Object?> _told(Future<void> call) =>
    call.then<Object?>((_) => null, onError: (Object error) => error);

int _since(DateTime started) =>
    DateTime.now().difference(started).inMilliseconds;

Matcher _refused([int code = 5]) => isA<WriteError>().having(
  (e) => (e.cause! as FileSystemException).osError!.errorCode,
  'code',
  code,
);

void registerWindowsPendingFolderTests() {
  group('a step refused while a folder on the way is pending', () {
    test('is made again until the folder is gone', () async {
      var asked = 0;
      var made = 0;
      final answer = await retryWhilePending(
        () async => ++made < 4 ? throw _denied : 'made',
        code: 5,
        isPending: () async => ++asked < 9,
      );
      expect(answer, 'made');
      expect(made, 4);
    });

    test('ends with its own refusal when the folder stays past the '
        'wait', () async {
      final started = DateTime.now();
      final error = await _told(
        retryWhilePending(
          () async => throw _denied,
          code: 5,
          isPending: () async => true,
          wait: const Duration(milliseconds: 60),
        ),
      );
      expect(error, same(_denied));
      expect(_since(started), greaterThanOrEqualTo(60));
    });

    test('with no folder pending is a real refusal, told after one more '
        'try', () async {
      var made = 0;
      final error = await _told(
        retryWhilePending(
          () async {
            made++;
            throw _denied;
          },
          code: 5,
          isPending: () async => false,
        ),
      );
      expect(error, same(_denied));
      expect(made, 2, reason: 'the folder can have gone between the two');
    });

    test('with another code is told at once, and nothing is asked', () async {
      const full = FileSystemException('full', 'x', OSError('full', 112));
      final error = await _told(
        retryWhilePending(
          () async => throw full,
          code: 5,
          isPending: () async => fail('asked'),
        ),
      );
      expect(error, same(full));
    });
  });

  group('on Windows, a folder whose delete is pending', () {
    late Directory dir;
    late FileSystemBackend store;
    late String folder;

    setUp(() async {
      dir = await makeTempDir('pending_folder_');
      store = FileSystemBackend(dir.path);
      await store.write('src', _one);
      folder = '${dir.path}/a'.replaceAll(r'\', '/');
    });

    tearDown(() async {
      await store.dispose();
      await dir.delete(recursive: true);
    });

    /// Marks the folder for deletion while a hold keeps it.
    Hold pending() {
      Directory(folder).createSync();
      final hold = holdFolder(folder);
      addTearDown(hold.release);
      markFolderForDeletion(folder);
      return hold;
    }

    test('is not there, and one that denies access is', () async {
      final os = currentFileSystemOs();
      final hold = pending();
      expect(() => Directory(folder).existsSync(), throwsA(anything));
      expect(await os.folderExists(folder), isFalse);
      hold.release();
      expect(await os.folderExists(folder), isFalse);
      Directory(folder).createSync();
      expect(await os.folderExists(folder), isTrue);
    });

    final calls = <String, (String, Future<void> Function(FileSystemBackend))>{
      'write': ('a/c', (s) => s.write('a/c', _one)),
      'writeStream': ('a/c', (s) => s.writeStream('a/c', Stream.value(_one))),
      'copy': ('a/c', (s) => s.copy('src', 'a/c')),
      'move': ('a/c', (s) => s.capabilities.mover!.move('src', 'a/c')),
      'write below it': ('a/b/c', (s) => s.write('a/b/c', _one)),
      'write of its own name': ('a', (s) => s.write('a', _one)),
    };
    for (final MapEntry(key: how, value: (key, call)) in calls.entries) {
      test('a $how waits until it is gone', () async {
        final timer = pending().releaseAfter(const Duration(milliseconds: 200));
        addTearDown(timer.cancel);
        final started = DateTime.now();
        expect(await _told(call(store)), isNull);
        expect(_since(started), greaterThanOrEqualTo(190));
        expect(await store.read(key), _one);
      });

      test('a $how fails with the system\'s refusal when it stays', () async {
        final hold = pending();
        final started = DateTime.now();
        // Windows says of the name itself that it is a folder.
        expect(await _told(call(store)), _refused(key == 'a' ? 336 : 5));
        final waited = _since(started);
        expect(waited, greaterThanOrEqualTo(900));
        expect(waited, lessThan(6000));
        hold.release();
        expect(await _told(call(store)), isNull);
      }, timeout: t(30));
    }

    test('a listing leaves it out, and a delete below it is done', () async {
      pending();
      final page = await store.listPage('', limit: 9);
      expect([for (final entry in page.entries) entry.key], ['src']);
      expect(await store.exists('a/c'), isFalse);
      expect(await _told(store.delete('a/c')), isNull);
    });
  }, skip: windowsHoldsAvailable() ? false : 'needs kernel32');

  group('on Windows, a folder that denies new files', () {
    test('refuses each call at once with access denied', () async {
      final dir = await makeTempDir('denied_folder_');
      addTearDown(() => dir.delete(recursive: true));
      final privilege = RestorePrivilegeOff.take();
      addTearDown(privilege.giveBack);
      final store = FileSystemBackend(dir.path);
      addTearDown(store.dispose);
      await store.write('src', _one);
      final folder = Directory('${dir.path}\\ro')..createSync();
      final deny = await Process.run('icacls', [
        folder.path,
        '/deny',
        '*S-1-1-0:(WD,AD)',
      ]);
      expect(deny.exitCode, 0, reason: '${deny.stdout}');
      addTearDown(
        () => Process.run('icacls', [folder.path, '/remove:d', '*S-1-1-0']),
      );
      for (final (how, call) in <(String, Future<void> Function())>[
        ('write', () => store.write('ro/c', _one)),
        ('copy', () => store.copy('src', 'ro/c')),
        ('move', () => store.capabilities.mover!.move('src', 'ro/c')),
        ('write below it', () => store.write('ro/x/c', _one)),
      ]) {
        final started = DateTime.now();
        expect(await _told(call()), _refused(), reason: how);
        expect(_since(started), lessThan(500), reason: how);
      }
      expect(await store.read('src'), _one);
    });
  }, skip: windowsHoldsAvailable() ? false : 'needs kernel32');
}
