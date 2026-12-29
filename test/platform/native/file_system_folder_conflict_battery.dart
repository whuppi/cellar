/// One call puts an object under a folder, or takes the last one out of it,
/// while another writes an object with the folder's name. Each is told what it
/// would have been told a moment earlier or a moment later: that it is done, or
/// the key it conflicts with, never that a file that is no object is in its way.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io' show FileSystemException, OSError, PathNotFoundException;
import 'dart:typed_data';

import 'package:cellar/backend.dart'
    show Durability, KeyConflictError, WriteBusyError, WriteError, WriteOptions;
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/platform/android/android_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/platform/ios/ios_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/platform/linux/linux_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/platform/macos/macos_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/platform/windows/windows_file_system_os.dart';
import 'package:cellar/src/foundation/event_loop/event_loop.dart';
import 'package:test/test.dart';

import '../../harness/host_win32_calls.dart';
import '../../harness/step_log.dart';
import '../../harness/volatile_file_system.dart';

const _bound = Duration(seconds: 4);

final Uint8List _under = Uint8List.fromList([1, 2, 3]);
final Uint8List _name = Uint8List.fromList([9, 9]);

Matcher _conflict(String key, String other) => isA<KeyConflictError>()
    .having((e) => e.key, 'key', key)
    .having((e) => e.conflictsWith, 'conflictsWith', other);

/// The mutating calls of the disk a test stops one instance before.
enum _Call { createFolder, writeFile, openWrite, copyFile, rename, deleteFile }

/// A disk that stops the first call [matches] is true for, before it is made,
/// until the test lets it go on.
final class _Stopped extends VolatileFileSystem {
  _Stopped({super.flushModel});

  bool Function(_Call call, String path)? matches;

  /// Whether the stop comes after the call instead.
  bool after = false;

  Completer<void> _reached = Completer<void>();
  Completer<void> _goOn = Completer<void>();

  Future<void> get reached =>
      _reached.future.boundedStep(_bound, 'the call reaches its stop');

  void goOn() => _goOn.complete();

  /// Stops at the next call that [when] is true for.
  void stopAt(
    bool Function(_Call call, String path) when, {
    bool after = false,
  }) {
    matches = when;
    this.after = after;
    _reached = Completer<void>();
    _goOn = Completer<void>();
  }

  Future<T> _at<T>(_Call call, String path, Future<T> Function() run) async {
    final here = matches?.call(call, path) ?? false;
    if (!here) return run();
    matches = null;
    if (after) {
      final answer = await run();
      _reached.complete();
      await _goOn.future;
      return answer;
    }
    _reached.complete();
    await _goOn.future;
    return run();
  }

  @override
  Future<List<String>> createFolder(String path) =>
      _at(_Call.createFolder, path, () => super.createFolder(path));

  @override
  Future<void> writeFile(String path, Uint8List bytes) =>
      _at(_Call.writeFile, path, () => super.writeFile(path, bytes));

  @override
  Future<FileWriter> openWrite(String path) =>
      _at(_Call.openWrite, path, () => super.openWrite(path));

  @override
  Future<void> copyFile(String fromPath, String toPath) =>
      _at(_Call.copyFile, toPath, () => super.copyFile(fromPath, toPath));

  @override
  Future<void> renameOver(String fromPath, String toPath) =>
      _at(_Call.rename, toPath, () => super.renameOver(fromPath, toPath));

  @override
  Future<void> deleteFile(String path) =>
      _at(_Call.deleteFile, path, () => super.deleteFile(path));
}

/// A call that puts an object at `a/c`.
typedef _Put = Future<void> Function(FileSystemBackend store);

final Map<String, _Put> _puts = {
  'write': (store) => store.write('a/c', _under),
  'writeStream': (store) => store.writeStream('a/c', Stream.value(_under)),
  'copy': (store) => store.copy('src', 'a/c'),
  'move': (store) => store.capabilities.mover!.move('src', 'a/c'),
};

Future<void> _someTurns() async {
  for (var i = 0; i < 200; i++) {
    await eventLoopTurn();
  }
}

/// What [call] ends with: null, or its error.
Future<Object?> _told(Future<void> call) => call
    .then<Object?>((_) => null, onError: (Object error) => error)
    .boundedStep(_bound, 'a call ends');

void registerFileSystemFolderConflictTests() {
  for (final model in FlushModel.values) {
    for (final level in Durability.values) {
      group('an object and a folder of one name, a ${model.name} disk, '
          '${level.name}:', () {
        late _Stopped disk;
        late FileSystemBackend one;
        late FileSystemBackend two;

        setUp(() async {
          disk = _Stopped(flushModel: model);
          FileSystemBackend open() =>
              fileSystemBackendWithSeams('/s', os: disk, durability: level);
          one = open();
          two = open();
          await one.write('src', _under);
          await two.write('other', _name);
        });

        /// Every file under the bucket that is not in cellar's own folder.
        Future<Set<String>> files() async => {
          for (final entry
              in await disk.listFolder('/s', recursive: true).toList())
            if (entry.isFile && !entry.path.startsWith('/s/.cellar/'))
              entry.path.substring(3),
        };

        for (final MapEntry(key: how, value: put) in _puts.entries) {
          test('a write of a, while a $how to a/c stands between its metadata '
              'file and its body, waits for it and names a/c', () async {
            disk.stopAt(
              (call, path) => call == _Call.rename && path == '/s/a/c',
            );
            final under = _told(put(one));
            await disk.reached;
            var ended = false;
            final write = _told(two.write('a', _name)).whenComplete(() {
              ended = true;
            });
            await _someTurns();
            expect(ended, isFalse, reason: 'it waits for the lock of a/c');
            disk.goOn();
            expect(await under, isNull);
            expect(await write, _conflict('a', 'a/c'));
            expect(await two.read('a/c'), _under);
            expect(await two.exists('a'), isFalse);
            expect(await files(), containsAll(['a/c', 'a/c.meta.json']));
            expect(await files(), isNot(contains('a.meta.json')));
          });

          // A move fills no temp.
          if (how != 'move') {
            test('a write of a, while a $how to a/c has filled its temp, is a '
                'WriteBusyError that says another write is in progress, and the '
                '$how is whole', () async {
              // A fill holds no lock: the temp is there, the commit is not begun.
              disk.stopAt(
                (call, path) =>
                    call != _Call.createFolder &&
                    path.startsWith('/s/a/.cellar_write.'),
                after: true,
              );
              final under = _told(put(one));
              await disk.reached;
              final error = await _told(two.write('a', _name));
              expect(error, isA<WriteBusyError>());
              final cause =
                  (error! as WriteError).cause! as FileSystemException;
              expect(cause.path, startsWith('/s/a/.cellar_write.'));
              expect(
                cause.message,
                allOf(contains('in progress'), contains('Another try')),
              );
              disk.goOn();
              expect(await under, isNull);
              expect(
                await _told(two.write('a', _name)),
                _conflict('a', 'a/c'),
                reason: 'the other try has its answer',
              );
              expect(await two.read('a/c'), _under);
              expect(await files(), isNot(contains('a.meta.json')));
            });
          }

          test('a $how to a/c whose empty folder a write of a took is told of '
              'a', () async {
            disk.stopAt(
              (call, path) => call == _Call.createFolder && path == '/s/a',
              after: true,
            );
            final under = _told(put(one));
            await disk.reached;
            expect(await _told(two.write('a', _name)), isNull);
            disk.goOn();
            expect(await under, _conflict('a/c', 'a'));
            expect(await two.read('a'), _name);
            expect(await two.read('src'), _under, reason: 'nothing was moved');
            expect(await files(), {
              'a',
              'a.meta.json',
              'src',
              'src.meta.json',
              'other',
              'other.meta.json',
            });
          });

          test(
            'a $how to a/c whose empty folder went with nothing in its place '
            'makes it again',
            () async {
              disk.stopAt(
                (call, path) => call == _Call.createFolder && path == '/s/a',
                after: true,
              );
              final under = _told(put(one));
              await disk.reached;
              expect(await _told(two.write('a', _name)), isNull);
              await two.delete('a');
              disk.goOn();
              expect(await under, isNull);
              expect(await two.read('a/c'), _under);
            },
          );
        }

        for (final how in ['delete', 'move']) {
          test('a write of a, while a $how of a/c stands before its metadata '
              'file goes, waits for it and is stored', () async {
            await one.write(
              'a/c',
              _under,
              const WriteOptions(metadata: {'m': '1'}),
            );
            disk.stopAt(
              (call, path) =>
                  call == _Call.deleteFile && path == '/s/a/c.meta.json',
            );
            final leaving = _told(
              how == 'delete'
                  ? one.delete('a/c')
                  : one.capabilities.mover!.move('a/c', 'z'),
            );
            await disk.reached;
            var ended = false;
            final write = _told(two.write('a', _name)).whenComplete(() {
              ended = true;
            });
            await _someTurns();
            expect(ended, isFalse, reason: 'it waits for the lock of a/c');
            disk.goOn();
            expect(await leaving, isNull);
            expect(await write, isNull);
            expect(await two.read('a'), _name);
            if (how == 'move') expect(await two.read('z'), _under);
          });
        }

        test('metadata with no body that a crash left goes, and the write is '
            'stored without a second round', () async {
          await one.write('a/c', _under);
          await disk.deleteFile('/s/a/c');
          expect(await _told(two.write('a', _name)), isNull);
          expect(await two.read('a'), _name);
          expect(await files(), isNot(contains('a/c.meta.json')));
        });

        test(
          'a file whose name is no key\'s stays, and the error names it; one '
          'with a key\'s name is an object',
          () async {
            for (final name in ['notes.txt', 'x.meta.json']) {
              await disk.createFolder('/s/b');
              await disk.writeFile('/s/b/$name', _bytes('not cellar\'s'));
              expect(
                await _told(two.write('b', _name)),
                _conflict('b', 'b/$name'),
              );
              await disk.deleteFile('/s/b/$name');
            }
            await disk.writeFile('/s/b/x!', _bytes('not cellar\'s'));
            final error = await _told(two.write('b', _name));
            expect(error, isA<WriteError>());
            expect(error, isNot(isA<WriteBusyError>()));
            final cause = (error! as WriteError).cause! as FileSystemException;
            expect(cause.path, '/s/b/x!');
            expect(cause.message, contains('is not an object'));
            expect(await disk.fileExists('/s/b/x!'), isTrue);
            expect(await files(), isNot(contains('b.meta.json')));
          },
        );

        test('a write of a, while the last object of 1.0.0 in the folder '
            'a.meta.json leaves, waits for it and is stored with no temp '
            'left', () async {
          await disk.createFolder('/s/a.meta.json');
          await disk.writeFile('/s/a.meta.json/c', _under);
          await disk.writeFile(
            '/s/a.meta.json/c.meta.json',
            _bytes('{"contentType":"c/t","metadata":{}}'),
          );
          disk.stopAt(
            (call, path) =>
                call == _Call.deleteFile && path.endsWith('/c.meta.json'),
          );
          final leaving = _told(one.delete('a.meta.json/c'));
          await disk.reached;
          var ended = false;
          final write = _told(two.write('a', _name)).whenComplete(() {
            ended = true;
          });
          await _someTurns();
          expect(ended, isFalse, reason: 'it waits for the lock of the key');
          disk.goOn();
          expect(await leaving, isNull);
          expect(await write, isNull);
          expect(await two.read('a'), _name);
          expect(await files(), {
            'a',
            'a.meta.json',
            'src',
            'src.meta.json',
            'other',
            'other.meta.json',
          });
        });
      });
    }
  }

  for (final (name, FileSystemOs system, code) in [
    ('macOS', MacosFileSystemOs(), 22),
    ('Windows', WindowsFileSystemOs(calls: hostWin32Calls()), 5),
  ]) {
    // What the system answers at times for a new name in a folder that is being
    // removed, and always for what it really refuses.
    FileSystemException refused(String path) =>
        FileSystemException('Cannot open file', path, OSError('no', code));

    group('a folder that goes under a call, as $name answers:', () {
      for (final MapEntry(key: how, value: put) in _puts.entries) {
        test(
          'a $how to a/c makes the folder again when it went under the call, '
          'whatever the system calls that',
          () async {
            final disk = _Going(system);
            final store = fileSystemBackendWithSeams('/s', os: disk);
            await store.write('src', _under);
            // What macOS answers for a new name in a folder that is being removed.
            disk.goes = refused;
            expect(await _told(put(store)), isNull);
            expect(disk.goes, isNull, reason: 'the folder went');
            expect(await store.read('a/c'), _under);
          },
        );

        test('a $how to a/c goes on when the folder went under the call and '
            'another call has made it again', () async {
          final disk = _Going(system)..comesBack = true;
          final store = fileSystemBackendWithSeams('/s', os: disk);
          await store.write('src', _under);
          disk.goes = _absent;
          expect(await _told(put(store)), isNull);
          expect(disk.goes, isNull, reason: 'the folder went');
          expect(await store.read('a/c'), _under);
        });
      }

      for (final MapEntry(key: how, value: put) in _puts.entries) {
        test('a refusal with the folder there is told at once by a '
            '$how, as it is', () async {
          final disk = _Going(system)
            ..stays = true
            ..always = true
            ..goes = refused;
          final store = fileSystemBackendWithSeams('/s', os: disk);
          await store.write('src', _under);
          final error = await _told(put(store));
          expect(_causeOf(error).osError!.errorCode, code);
          expect(_causeOf(error).message, 'Cannot open file');
          expect(disk.tries, 1);
        });
      }

      for (final (what, error, comesBack) in [
        ('a refusal whose folder is gone each time', refused, false),
        ('a missing name whose folder is there each time', _absent, true),
      ]) {
        test('$what is told as it is after sixteen rounds', () async {
          final disk = _Going(system)
            ..comesBack = comesBack
            ..always = true
            ..goes = error;
          final store = fileSystemBackendWithSeams('/s', os: disk);
          await store.write('src', _under);
          final told = _causeOf(await _told(store.write('a/c', _under)));
          expect(told.osError!.errorCode, error('').osError!.errorCode);
          expect(told.message, error('').message);
          expect(disk.tries, 16);
        });
      }

      test('a failure of another cause is told at once, the folder there or '
          'not', () async {
        for (final back in [true, false]) {
          final disk = _Going(system)
            ..comesBack = back
            ..always = true
            ..goes = (path) => FileSystemException(
              'Cannot open file',
              path,
              const OSError('another cause', 28),
            );
          final store = fileSystemBackendWithSeams('/s', os: disk);
          await store.write('src', _under);
          final error = await _told(store.write('a/c', _under));
          expect(_causeOf(error).osError!.errorCode, 28);
          expect(disk.tries, 1);
        }
      });

      test('a folder that goes while the next one is made in it is made '
          'again', () async {
        final disk = _Going(system)..folderGoes = true;
        final store = fileSystemBackendWithSeams('/s', os: disk);
        expect(await _told(store.write('a/b/c', _under)), isNull);
        expect(disk.folderTries, 2);
        expect(await store.read('a/b/c'), _under);
      });

      test(
        'a folder that goes while the next one is made in it, with an object '
        'put in its place, is a conflict with that object',
        () async {
          final disk = _Going(system)
            ..folderGoes = true
            ..objectTakesPlace = true;
          final store = fileSystemBackendWithSeams('/s', os: disk);
          expect(
            await _told(store.write('a/b/c', _under)),
            _conflict('a/b/c', 'a'),
          );
        },
      );

      test('a folder whose name the system refuses is told as it is, after one '
          'more try', () async {
        final disk = _Going(system)..refusesFolder = true;
        final store = fileSystemBackendWithSeams('/s', os: disk);
        final error = await _told(store.write('a/b/c', _under));
        expect(_causeOf(error).osError!.errorCode, code);
        expect(_causeOf(error).message, 'Creation failed');
        expect(disk.folderTries, 2);
      });
    });
  }

  test('each system says which numbers mean that a folder is gone, and which '
      'may', () {
    FileSystemException of(int code) =>
        FileSystemException('x', '/s', OSError('x', code));
    for (final (name, os, gone, going) in [
      ('macOS', MacosFileSystemOs(), {2}, {22}),
      ('iOS', IosFileSystemOs(), {2}, {22}),
      ('Linux', LinuxFileSystemOs(), {2}, <int>{}),
      ('Android', AndroidFileSystemOs(), {2}, <int>{}),
      ('Windows', WindowsFileSystemOs(calls: hostWin32Calls()), {2, 3}, {5}),
    ]) {
      expect(
        {
          for (var code = 0; code < 400; code++)
            if (os.isFolderGone(of(code))) code,
        },
        gone,
        reason: name,
      );
      expect(
        {
          for (var code = 0; code < 400; code++)
            if (os.mayBeFolderGoing(of(code))) code,
        },
        going,
        reason: name,
      );
      // The SDK gives this type to a refused name on Windows (123).
      expect(
        os.isFolderGone(
          const PathNotFoundException('/s', OSError('refused', 123)),
        ),
        isFalse,
        reason: name,
      );
    }
  });

  test('with no file locks the error says what is not known', () async {
    final disk = _Stopped()..lockSupported = false;
    final one = fileSystemBackendWithSeams('/s', os: disk);
    final two = fileSystemBackendWithSeams('/s', os: disk);
    await one.write('a/c', _under);
    await two.exists('a/c');
    disk.stopAt(
      (call, path) => call == _Call.deleteFile && path == '/s/a/c.meta.json',
    );
    final leaving = _told(one.delete('a/c'));
    await disk.reached;
    final error = await _told(two.write('a', _name));
    expect(error, isNot(isA<WriteBusyError>()));
    expect(
      ((error! as WriteError).cause! as FileSystemException).message,
      allOf(contains('not known'), contains('Another try')),
    );
    disk.goOn();
    expect(await leaving, isNull);
    expect(await _told(two.write('a', _name)), isNull);
  });

  test('a temp whose owner file is gone is not said to be a write in '
      'progress', () async {
    final disk = _Stopped();
    final store = fileSystemBackendWithSeams('/s', os: disk);
    await store.write('other', _under);
    const temp = '/s/a/.cellar_write.aaaaaaaaaaaaaaaa0000000000000001';
    await disk.createFolder('/s/a');
    await disk.writeFile(temp, _under);
    final error = await _told(store.write('a', _name));
    expect(error, isA<WriteError>());
    expect(error, isNot(isA<WriteBusyError>()));
    final cause = (error! as WriteError).cause! as FileSystemException;
    expect(cause.path, temp);
    expect(cause.message, contains('not known'));
    expect(await disk.fileExists(temp), isTrue);
  });

  test('a write that meets no other call opens one lock file, beside the '
      'counter\'s, which is open', () async {
    final disk = _Locks();
    final store = fileSystemBackendWithSeams('/s', os: disk);
    await store.write('a/c', _under);
    await store.delete('a/c');
    disk.asked.clear();
    // The empty folder is in the way, and nobody is at work under it.
    await store.write('a', _name);
    expect(disk.asked, hasLength(1));
  });
}

Uint8List _bytes(String text) => Uint8List.fromList(utf8.encode(text));

/// A disk that lists every lock asked for.
final class _Locks extends VolatileFileSystem {
  final List<String> asked = [];

  @override
  Future<StoreLock> lockFile(
    String path, {
    Duration wait = storeLockWait,
    bool shared = false,
  }) {
    asked.add(path);
    return super.lockFile(path, wait: wait, shared: shared);
  }
}

FileSystemException _causeOf(Object? error) =>
    (error! as WriteError).cause! as FileSystemException;

FileSystemException _absent(String path) => PathNotFoundException(
  path,
  const OSError('No such file or directory', 2),
  'Cannot open file',
);

/// A disk whose folder `/s/a` another call removes, empty, under the first call
/// that puts a name into it: that call fails with what [goes] gives.
final class _Going extends VolatileFileSystem {
  _Going(this.system);

  /// Says what an error means.
  final FileSystemOs system;

  @override
  bool isFolderGone(FileSystemException error) => system.isFolderGone(error);

  @override
  bool mayBeFolderGoing(FileSystemException error) =>
      system.mayBeFolderGoing(error);

  FileSystemException Function(String path)? goes;

  /// Whether the folder is there again before the call has its answer.
  bool comesBack = false;

  /// Whether the call fails with the folder left where it is.
  bool stays = false;

  /// Whether every such call fails, not only the first.
  bool always = false;

  /// The calls that failed so.
  int tries = 0;

  /// Whether `/s/a` goes under the first call that makes `/s/a/b`.
  bool folderGoes = false;

  /// Whether an object `a` is there when `/s/a` has gone so.
  bool objectTakesPlace = false;

  /// Whether the system refuses the name `/s/a/b`.
  bool refusesFolder = false;

  /// The calls that made `/s/a/b`, or tried to.
  int folderTries = 0;

  Future<void> _put(String path) async {
    final error = goes;
    if (error == null || !path.startsWith('/s/a/')) return;
    if (!always) goes = null;
    tries++;
    if (!stays) await super.deleteFolder('/s/a', recursive: false);
    if (comesBack) await super.createFolder('/s/a');
    throw error(path);
  }

  @override
  Future<List<String>> createFolder(String path) async {
    if (path != '/s/a/b' || await folderExists(path)) {
      return super.createFolder(path);
    }
    folderTries++;
    if (!folderGoes && !refusesFolder) return super.createFolder(path);
    await super.createFolder('/s/a');
    if (folderGoes) await super.deleteFolder('/s/a', recursive: false);
    if (objectTakesPlace) await super.writeFile('/s/a', _name);
    folderGoes = false;
    throw FileSystemException(
      'Creation failed',
      path,
      OSError('no', system is WindowsFileSystemOs ? 5 : 22),
    );
  }

  @override
  Future<void> writeFile(String path, Uint8List bytes) async {
    await _put(path);
    return super.writeFile(path, bytes);
  }

  @override
  Future<FileWriter> openWrite(String path) async {
    await _put(path);
    return super.openWrite(path);
  }

  @override
  Future<void> copyFile(String fromPath, String toPath) async {
    await _put(toPath);
    return super.copyFile(fromPath, toPath);
  }
}
