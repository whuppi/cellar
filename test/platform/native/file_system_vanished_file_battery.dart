/// A file with the name of a metadata file is cellar's own, or an object that
/// 1.0.0 stored, and it takes more than one look at the disk to tell. Here
/// another call takes the file away, or puts it back, between two of the looks:
/// a file that has gone is nobody's object and in nobody's way.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io' show FileSystemException, OSError;
import 'dart:typed_data';

import 'package:cellar/backend.dart'
    show
        Durability,
        InvalidKeyError,
        KeyConflictError,
        ObjectNotFoundError,
        PreconditionFailedError;
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/foundation/event_loop/event_loop.dart';
import 'package:test/test.dart';

import '../../harness/step_log.dart';
import '../../harness/volatile_file_system.dart';

const _bound = Duration(seconds: 4);

final Uint8List _body = Uint8List.fromList([1, 2, 3]);
final Uint8List _other = Uint8List.fromList([9, 9]);

/// What 1.0.0 wrote in a metadata file, and what a caller's object may hold.
const _metadataShape = '{"contentType":null,"metadata":{}}';

Uint8List _bytes(String text) => Uint8List.fromList(utf8.encode(text));

/// The calls a test comes before.
enum _Call { exists, stat, read, deleteFile }

/// A disk that runs a step of the test before a call, the first time the call
/// is made for a path.
final class _Between extends VolatileFileSystem {
  final Map<(_Call, String), Future<void> Function()> _steps = {};

  void before(_Call call, String path, Future<void> Function() step) =>
      _steps[(call, path)] = step;

  bool isWaiting(_Call call, String path) => _steps.containsKey((call, path));

  Future<void> _at(_Call call, String path) async =>
      _steps.remove((call, path))?.call();

  @override
  Future<bool> fileExists(String path) async {
    await _at(_Call.exists, path);
    return super.fileExists(path);
  }

  @override
  Future<FileFacts?> statFile(String path) async {
    await _at(_Call.stat, path);
    return super.statFile(path);
  }

  @override
  Future<Uint8List> readFile(String path) async {
    await _at(_Call.read, path);
    return super.readFile(path);
  }

  @override
  Future<void> deleteFile(String path) async {
    await _at(_Call.deleteFile, path);
    return super.deleteFile(path);
  }
}

/// What [call] ends with: null, or its error.
Future<Object?> _told(Future<void> call) => call
    .then<Object?>((_) => null, onError: (Object error) => error)
    .boundedStep(_bound, 'a call ends');

/// A call that has removed a body and stands before the metadata file.
final class _Leaving {
  _Leaving(_Between disk, String metadataFile, Future<void> Function() call) {
    disk.before(_Call.deleteFile, metadataFile, () {
      _reached.complete();
      return _goOn.future;
    });
    _answer = _told(call());
  }

  final Completer<void> _reached = Completer<void>();
  final Completer<void> _goOn = Completer<void>();
  late final Future<Object?> _answer;

  Future<void> get reached =>
      _reached.future.boundedStep(_bound, 'the call reaches the file');

  /// Lets the call end, which it does well.
  Future<void> end() async {
    _goOn.complete();
    expect(await _answer, isNull);
  }
}

void registerFileSystemVanishedFileTests() {
  group('a metadata file that goes between two looks:', () {
    late _Between disk;
    late FileSystemBackend one;
    late FileSystemBackend two;

    void open({bool locks = true}) {
      disk = _Between()..lockSupported = locks;
      one = fileSystemBackendWithSeams('/s', os: disk);
      two = fileSystemBackendWithSeams('/s', os: disk);
    }

    Future<List<String>> listed(FileSystemBackend store) async => [
      for (final entry in (await store.listPage('', limit: 100)).entries)
        entry.key,
    ];

    setUp(open);

    for (final MapEntry(key: how, value: leave)
        in <String, Future<void> Function()>{
          'delete': () => one.delete('a/c'),
          'move': () => one.capabilities.mover!.move('a/c', 'z'),
        }.entries) {
      for (final shared in [true, false]) {
        test('a $how of a/c ends while a write of a looks at its metadata '
            'file, ${shared ? 'one instance' : 'two instances'}: the write is '
            'stored', () async {
          if (shared) two = one;
          await one.write('a/c', _body);
          await two.write('other', _other);
          final leaving = _Leaving(disk, '/s/a/c.meta.json', leave);
          await leaving.reached;
          disk.before(_Call.read, '/s/a/c.meta.json', leaving.end);
          expect(await _told(two.write('a', _other)), isNull);
          expect(disk.isWaiting(_Call.read, '/s/a/c.meta.json'), isFalse);
          expect(await two.read('a'), _other);
        });
      }

      test('a $how of a/c with damaged metadata stands before that file: a '
          'write of a waits for it and is stored', () async {
        await one.write('a/c', _body);
        await two.write('other', _other);
        await disk.writeFile('/s/a/c.meta.json', _bytes('{"conte'));
        final leaving = _Leaving(disk, '/s/a/c.meta.json', leave);
        await leaving.reached;
        var ended = false;
        final write = _told(two.write('a', _other)).whenComplete(() {
          ended = true;
        });
        for (var i = 0; i < 200; i++) {
          await eventLoopTurn();
        }
        expect(ended, isFalse, reason: 'it waits for the lock of a/c');
        await leaving.end();
        expect(await write, isNull);
        expect(await two.read('a'), _other);
      });
    }

    test('damaged metadata is taken for an object while a delete stands '
        'before it, and for good when a crash cuts the delete there', () async {
      const file = '/s/a.meta.json';
      const damaged = '{"conte';
      Future<void> isTakenForAnObject(FileSystemBackend store) async {
        expect(await listed(store), ['a.meta.json', 'other']);
        expect(await store.read('a.meta.json'), _bytes(damaged));
        expect(await store.exists('a.meta.json'), isTrue);
        expect((await store.head('a.meta.json'))!.size, damaged.length);
        expect(await store.exists('a'), isFalse);
      }

      await one.write('a', _body);
      await two.write('other', _other);
      await disk.writeFile(file, _bytes(damaged));
      final leaving = _Leaving(disk, file, () => one.delete('a'));
      await leaving.reached;
      await isTakenForAnObject(two);
      await leaving.end();
      expect(await listed(two), ['other']);
      expect(await two.exists('a.meta.json'), isFalse);

      // What a crash between the two steps leaves, seen by the next open.
      await disk.writeFile(file, _bytes(damaged));
      await isTakenForAnObject(fileSystemBackendWithSeams('/s', os: disk));
    });

    test('with no file locks, a write of a that meets the metadata file a '
        'delete of a takes away is stored', () async {
      open(locks: false);
      await one.write('a', _body);
      await two.write('other', _other);
      final leaving = _Leaving(disk, '/s/a.meta.json', () => one.delete('a'));
      await leaving.reached;
      disk.before(_Call.read, '/s/a.meta.json', leaving.end);
      expect(await _told(two.write('a', _other)), isNull);
      expect(disk.isWaiting(_Call.read, '/s/a.meta.json'), isFalse);
      expect(await two.read('a'), _other);
    });

    // The file is back before the call after the failed read: [again].
    for (final again in [_Call.stat, _Call.exists]) {
      test('a listing names no metadata file that goes and comes back with a '
          'new object (before the next ${again.name})', () async {
        await one.write('a', _body);
        await two.write('other', _other);
        final leaving = _Leaving(disk, '/s/a.meta.json', () => one.delete('a'));
        await leaving.reached;
        disk.before(_Call.read, '/s/a.meta.json', () async {
          await leaving.end();
          disk.before(again, '/s/a.meta.json', () => one.write('a', _other));
        });
        expect(await listed(two), ['other']);
        expect(disk.isWaiting(_Call.read, '/s/a.meta.json'), isFalse);
      });
    }
  });

  group('a power cut after a strict call has returned leaves no damaged '
      'metadata alone:', () {
    final calls = <String, Future<void> Function(FileSystemBackend store)>{
      'move': (store) => store.capabilities.mover!.move('d/src', 'dst'),
      'move in one folder': (store) =>
          store.capabilities.mover!.move('d/src', 'd/dst'),
      'delete': (store) => store.delete('d/src'),
      'copy, then delete': (store) async {
        await store.copy('d/src', 'dst');
        await store.delete('d/src');
      },
      'write over it': (store) => store.write('d/src', _other),
      'deletePrefix of a part of the name': (store) =>
          store.deletePrefix('d/sr'),
      'deletePrefix of the folder': (store) => store.deletePrefix('d/'),
      'clear': (store) => store.capabilities.clearer!.clear(),
    };
    for (final MapEntry(key: how, value: call) in calls.entries) {
      for (final model in FlushModel.values) {
        for (final fileByFile in [
          false,
          if (how.endsWith('the folder') || how == 'clear') true,
        ]) {
          test('$how, a ${model.name} disk'
              '${fileByFile ? ', file by file' : ''}', () async {
            for (final damaged in ['{"conte', '{"contentType":5,"mine":1}']) {
              final disk = _KeepsFolders(flushModel: model)
                ..keepsFolders = fileByFile;
              final store = fileSystemBackendWithSeams(
                '/s',
                os: disk,
                durability: Durability.strict,
              );
              await store.write('d/src', _body);
              await store.write('d/other', _other);
              // The sixteen lock files are there before the cut.
              await store.deletePrefix('none/');
              await disk.writeFile('/s/d/src.meta.json', _bytes(damaged));
              disk.settle();
              await call(store);
              var states = 0;
              for (final state in disk.differentCrashStates()) {
                states++;
                final next = fileSystemBackendWithSeams('/s', os: state);
                final page = await next.listPage('', limit: 100);
                expect(
                  [
                    for (final entry in page.entries)
                      if (entry.key.endsWith('.meta.json')) entry.key,
                  ],
                  isEmpty,
                  reason: damaged,
                );
              }
              expect(states, greaterThan(0));
            }
          });
        }
      }
    }
  });

  group('a key that ends in .meta.json and is an object of 1.0.0:', () {
    late _Between disk;
    late FileSystemBackend store;
    const key = 'x.meta.json';
    const file = '/s/x.meta.json';

    setUp(() async {
      disk = _Between();
      store = fileSystemBackendWithSeams('/s', os: disk);
      await store.write('other', _other);
    });

    final reads = <String, Future<Object?> Function()>{
      'read': () => store.read(key),
      'readRange': () => store.readRange(key, start: 0, length: 1),
      'readStream': () => store.readStream(key).drain<void>(),
      'verify': () => store.capabilities.verifier!.verify(key),
      'materialize': () => store.capabilities.materializer!.materialize(key),
      'copy': () => store.copy(key, 'to'),
      'move': () => store.capabilities.mover!.move(key, 'to'),
      'move to itself': () => store.capabilities.mover!.move(key, key),
      'replaceMetadata': () => store.replaceMetadata(key),
    };

    Future<void> isMissing() async {
      for (final MapEntry(key: how, value: call) in reads.entries) {
        expect(
          await _told(call()),
          isA<ObjectNotFoundError>().having((e) => e.key, 'key', key),
          reason: how,
        );
      }
      expect(await store.head(key), isNull);
      expect(await store.exists(key), isFalse);
      expect(await _told(store.delete(key)), isNull);
      expect(
        await _told(store.delete(key, ifMatch: 'e')),
        isA<PreconditionFailedError>(),
      );
    }

    test('a missing one is a missing key on every call', isMissing);

    for (final (what, text, own) in [
      ('a body of its own', 'hello', false),
      ('a body that looks like metadata', _metadataShape, true),
    ]) {
      test('one with $what is read, stands in the way of x, and is missing '
          'once deleted', () async {
        await disk.writeFile(file, _bytes(text));
        if (own) {
          await disk.writeFile('$file.meta.json', _bytes(_metadataShape));
        }
        expect(await store.read(key), _bytes(text));
        expect(await store.exists(key), isTrue);
        final page = await store.listPage('', limit: 100);
        expect([for (final entry in page.entries) entry.key], ['other', key]);
        expect(
          await _told(store.write('x', _body)),
          isA<KeyConflictError>()
              .having((e) => e.key, 'key', 'x')
              .having((e) => e.conflictsWith, 'conflictsWith', key),
        );
        await store.delete(key);
        await isMissing();
        expect(await _told(store.write('x', _body)), isNull);
        expect(await _told(store.read(key)), isA<InvalidKeyError>());
      });

      // An object with a metadata file is known by that file, any other by its
      // content.
      for (final (call, path) in [
        if (own) ...[
          (_Call.exists, '$file.meta.json'),
          (_Call.exists, file),
        ] else
          (_Call.read, file),
      ]) {
        test('one with $what, deleted before the ${call.name} of '
            '${path.substring(3)}, is a missing key', () async {
          for (final MapEntry(key: how, value: read) in reads.entries) {
            // These hold the lock of the key: no delete comes in between.
            if (how == 'move' || how == 'replaceMetadata') continue;
            await disk.writeFile(file, _bytes(text));
            if (own) {
              await disk.writeFile('$file.meta.json', _bytes(_metadataShape));
            }
            disk.before(call, path, () async {
              await disk.deleteFile(file);
              await disk.deleteFile('$file.meta.json');
            });
            expect(
              await _told(read()),
              isA<ObjectNotFoundError>().having((e) => e.key, 'key', key),
              reason: how,
            );
            expect(disk.isWaiting(call, path), isFalse, reason: how);
          }
        });
      }
    }
  });
}

/// A disk that can refuse the rename of a folder, as Windows does while a file
/// in it is open: a prefix delete then goes file by file.
final class _KeepsFolders extends VolatileFileSystem {
  _KeepsFolders({super.flushModel});

  bool keepsFolders = false;

  @override
  Future<void> renameFolder(String fromPath, String toPath) async {
    if (keepsFolders) {
      throw FileSystemException(
        'Rename failed',
        fromPath,
        const OSError('Access is denied', 5),
      );
    }
    return super.renameFolder(fromPath, toPath);
  }
}
