/// No call of the file system's port, a read, a look, a lock or a change, lets
/// its raw `FileSystemException` reach a caller of `FileSystemBackend`, of a
/// capability it offers or of a handle it gave: every failure is a
/// `StorageError` with the system's error as its cause.
///
/// Each operation is run once for each port call it makes, with that call
/// refused, on a backend that opens its store in the operation and on one that
/// has opened it.
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:cellar/backend.dart' hide FileSystemBackend;
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/contract/capabilities/cellar_names_stamper.dart';
import 'package:cellar/src/contract/capabilities/object_mover.dart';
import 'package:test/test.dart';

import '../../harness/test_encryption.dart';
import '../../harness/temp_dir.dart';
import '../../harness/timeouts.dart';
import '../../harness/volatile_file_system.dart';

Uint8List _bytes(String text) => Uint8List.fromList(text.codeUnits);

final _body = _bytes('a body of some length');

const _denied = FileSystemException(
  'Permission denied',
  '/store',
  OSError('Permission denied', 13),
);

const _full = FileSystemException(
  'No space left on device',
  '/store',
  OSError('No space left on device', 28),
);

/// A disk that refuses one call of the port, whatever the call is.
final class _RefusingDisk extends VolatileFileSystem {
  /// How many calls of the port were made, a refused one included.
  int portCalls = 0;
  int? _at;
  FileSystemException _error = _denied;

  /// The name of the call that was refused, or null when none was.
  String? refused;

  final Completer<void> _refusal = Completer();

  /// Completes when a call was refused.
  Future<void> get refusal => _refusal.future;

  /// The folder that lies on a disk of its own, so no rename crosses its edge;
  /// null when there is one disk.
  String? secondDevice;

  /// Refuses the [n]-th call from now with [error].
  void refuseCall(int n, FileSystemException error) {
    _at = portCalls + n;
    _error = error;
  }

  void _call(String name) {
    portCalls++;
    if (portCalls != _at) return;
    refused = name;
    if (!_refusal.isCompleted) _refusal.complete();
    throw _error;
  }

  @override
  Future<void> deleteFile(String path) async {
    _call('deleteFile $path');
    return super.deleteFile(path);
  }

  @override
  Future<void> renameOver(String fromPath, String toPath) async {
    _call('renameOver $toPath');
    return super.renameOver(fromPath, toPath);
  }

  @override
  Future<void> renameFolder(String fromPath, String toPath) async {
    _call('renameFolder $toPath');
    final other = secondDevice;
    if (other != null &&
        fromPath.startsWith('$other/') != toPath.startsWith('$other/')) {
      throw FileSystemException(
        'Invalid cross-device link',
        fromPath,
        const OSError('Invalid cross-device link', 18),
      );
    }
    return super.renameFolder(fromPath, toPath);
  }

  @override
  Future<List<String>> createFolder(String path) async {
    _call('createFolder $path');
    return super.createFolder(path);
  }

  @override
  Future<bool> fileExists(String path) async {
    _call('fileExists $path');
    return super.fileExists(path);
  }

  @override
  Future<bool> folderExists(String path) async {
    _call('folderExists $path');
    return super.folderExists(path);
  }

  @override
  Future<FileFacts?> statFile(String path) async {
    _call('statFile $path');
    return super.statFile(path);
  }

  @override
  Future<DateTime?> statFolder(String path) async {
    _call('statFolder $path');
    return super.statFolder(path);
  }

  @override
  Future<bool> sameFile(String pathA, String pathB) async {
    _call('sameFile $pathA');
    return super.sameFile(pathA, pathB);
  }

  @override
  Future<Uint8List> readFile(String path) async {
    _call('readFile $path');
    return super.readFile(path);
  }

  @override
  Future<Uint8List> readFilePrefix(String path, {required int max}) async {
    _call('readFilePrefix $path');
    return super.readFilePrefix(path, max: max);
  }

  @override
  Future<Uint8List> readFileRange(
    String path, {
    required int start,
    required int length,
  }) async {
    _call('readFileRange $path');
    return super.readFileRange(path, start: start, length: length);
  }

  @override
  Stream<List<int>> openRead(String path) async* {
    _call('openRead $path');
    yield* super.openRead(path);
  }

  @override
  Stream<FolderEntry> listFolder(
    String path, {
    required bool recursive,
  }) async* {
    _call('listFolder $path');
    yield* super.listFolder(path, recursive: recursive);
  }

  @override
  Stream<String> linksUnder(String path) async* {
    _call('linksUnder $path');
    yield* super.linksUnder(path);
  }

  @override
  Future<void> writeFile(String path, Uint8List bytes) async {
    _call('writeFile $path');
    return super.writeFile(path, bytes);
  }

  @override
  Future<FileWriter> openWrite(String path) async {
    _call('openWrite $path');
    return _RefusingWriter(this, await super.openWrite(path));
  }

  @override
  Future<void> copyFile(String fromPath, String toPath) async {
    _call('copyFile $toPath');
    return super.copyFile(fromPath, toPath);
  }

  @override
  Future<void> deleteFolder(String path, {required bool recursive}) async {
    _call('deleteFolder $path');
    return super.deleteFolder(path, recursive: recursive);
  }

  @override
  Future<void> flush({
    required List<String> files,
    required List<String> folders,
    required Durability level,
  }) async {
    _call('flush');
    return super.flush(files: files, folders: folders, level: level);
  }

  @override
  Future<void> hardLink(String existingPath, String linkPath) async {
    _call('hardLink $linkPath');
    return super.hardLink(existingPath, linkPath);
  }

  @override
  Future<HeldFile?> holdOpen(String path) async {
    _call('holdOpen $path');
    return super.holdOpen(path);
  }

  @override
  Future<void> overwriteFile(String path, Uint8List bytes) async {
    _call('overwriteFile $path');
    return super.overwriteFile(path, bytes);
  }

  @override
  Future<void> setModified(String path, DateTime time) async {
    _call('setModified $path');
    return super.setModified(path, time);
  }

  @override
  Future<void> sweepTombstones(
    String baseDir, {
    required bool Function(String path) isTombstone,
  }) async {
    _call('sweepTombstones');
    return super.sweepTombstones(baseDir, isTombstone: isTombstone);
  }

  @override
  Future<StoreLock> lockFile(
    String path, {
    Duration wait = storeLockWait,
    bool shared = false,
  }) async {
    _call('lockFile $path');
    return _RefusingLock(
      this,
      path,
      await super.lockFile(path, wait: wait, shared: shared),
    );
  }
}

final class _RefusingWriter implements FileWriter {
  _RefusingWriter(this._disk, this._inner);

  final _RefusingDisk _disk;
  final FileWriter _inner;

  @override
  Future<void> add(List<int> bytes) async {
    _disk._call('add');
    return _inner.add(bytes);
  }

  @override
  Future<void> close() async {
    _disk._call('close');
    return _inner.close();
  }
}

/// A lock whose release can fail once the lock is given up, as the Windows
/// port's can: the unlock fails and the file is closed all the same.
final class _RefusingLock implements StoreLock {
  _RefusingLock(this._disk, this._path, this._inner);

  final _RefusingDisk _disk;
  final String _path;
  final StoreLock _inner;
  bool _released = false;

  @override
  Future<void> release() async {
    if (_released) return;
    _released = true;
    await _inner.release();
    _disk._call('release $_path');
  }
}

/// One public operation, and the keys its failure may name.
final class _Operation {
  const _Operation(
    this.name,
    this.act, {
    this.keys = const {'k'},
    this.arrange,
  });

  final String name;
  final Future<void> Function(FileSystemBackend b) act;

  /// The keys its error may name, a failed opening of the store included.
  final Set<String> keys;

  /// What the operation needs, made before a call is refused; the answer is
  /// given back after the run.
  final Future<void> Function(FileSystemBackend b)? arrange;
}

VolumeHost _volumes(FileSystemBackend b) => b.capabilities.volumes!;

EncryptedBackend _layer(FileSystemBackend b) => encryptedOver(b);

Future<void> _ignoreMissing(Future<Object?> call) async {
  try {
    await call;
  } on ObjectNotFoundError {
    // The answer for a key that is not there.
  }
}

Stream<List<int>> _chunks() async* {
  yield _body.sublist(0, 4);
  yield _body.sublist(4);
}

final _operations = <_Operation>[
  _Operation('read', (b) => b.read('k')),
  _Operation(
    'read of a missing key',
    (b) => _ignoreMissing(b.read('k9')),
    keys: {'k9'},
  ),
  _Operation('readStream', (b) => b.readStream('k').drain<void>()),
  _Operation(
    'readStream of a missing key',
    (b) => _ignoreMissing(b.readStream('k9').drain<void>()),
    keys: {'k9'},
  ),
  _Operation('readRange', (b) => b.readRange('k', start: 1, length: 3)),
  _Operation(
    'readRange of a missing key',
    (b) => _ignoreMissing(b.readRange('k9', start: 1, length: 3)),
    keys: {'k9'},
  ),
  _Operation('head', (b) => b.head('k')),
  _Operation('head of a missing key', (b) => b.head('k9'), keys: {'k9'}),
  _Operation('exists', (b) => b.exists('k')),
  _Operation('exists of a missing key', (b) => b.exists('k9'), keys: {'k9'}),
  _Operation(
    'listPage',
    (b) => b.listPage('', limit: 10, withInfo: true),
    keys: {''},
  ),
  _Operation(
    'walk',
    (b) => b.walk('d/', withInfo: true).drain<void>(),
    keys: {'d/'},
  ),
  _Operation('write', (b) => b.write('k', _body)),
  _Operation('writeStream', (b) => b.writeStream('k', _chunks())),
  _Operation('delete', (b) => b.delete('k')),
  _Operation('deletePrefix', (b) => b.deletePrefix('d/'), keys: {'d/'}),
  _Operation('copy', (b) => b.copy('k', 'k2'), keys: {'k', 'k2'}),
  _Operation(
    'replaceMetadata',
    (b) => b.replaceMetadata('k', metadata: {'a': '2'}),
  ),
  _Operation(
    'mover: move',
    (b) => b.capabilities.mover!.move('k', 'k2'),
    keys: {'k', 'k2'},
  ),
  _Operation(
    'mover: moveRewritingMetadata',
    (b) => (b.capabilities.mover! as MetadataRewritingMover)
        .moveRewritingMetadata('k', 'k2', (_) => {'a': '2'}),
    keys: {'k', 'k2'},
  ),
  _Operation('verifier: verify', (b) => b.capabilities.verifier!.verify('k')),
  _Operation(
    'otherWriters: commitToken',
    (b) => b.capabilities.otherWriters!.commitToken(),
    keys: {''},
  ),
  _Operation(
    'otherWriters: settle',
    (b) => b.capabilities.otherWriters!.settle(),
    keys: {''},
  ),
  _Operation(
    'leftovers: sweep',
    (b) => b.capabilities.leftovers!.sweep(),
    keys: {''},
  ),
  _Operation(
    'clearer: clear',
    (b) => b.capabilities.clearer!.clear(),
    keys: {'', 'v'},
    arrange: (b) => _volumes(b).create('v'),
  ),
  _Operation(
    'ageStamps: stamp',
    (b) async {
      final etag = _etag;
      await b.capabilities.ageStamps!.stamp(
        'k',
        agedFrom: DateTime.utc(2026),
        ifMatch: etag,
      );
    },
    arrange: (b) async {
      _etag = (await b.head('k'))!.etag!;
    },
  ),
  _Operation(
    'ageStamps: stampCellarNames',
    (b) => (b.capabilities.ageStamps! as CellarNamesStamper).stampCellarNames(
      'k',
      (metadata) => {...metadata, 'cellar.test': '1'},
    ),
  ),
  _Operation('keyLocks: take and release', (b) async {
    final lock = await b.capabilities.keyLocks!.take(
      'k',
      KeyLockSpace.change,
      exclusive: true,
      wait: true,
    );
    await lock!.release();
  }),
  _Operation('volumes: create', (b) => _volumes(b).create('v'), keys: {'v'}),
  _Operation(
    'volumes: keys',
    (b) => _volumes(b).keys(''),
    keys: {''},
    arrange: (b) => _volumes(b).create('v'),
  ),
  _Operation(
    'volumes: size',
    (b) => _volumes(b).size('v'),
    keys: {'v'},
    arrange: (b) => _volumes(b).create('v'),
  ),
  _Operation(
    'volumes: delete',
    (b) => _volumes(b).delete('v'),
    keys: {'v'},
    arrange: (b) => _volumes(b).create('v'),
  ),
  _Operation(
    'volumes: copyTo',
    (b) => _volumes(b).copyTo('v', _volumes(b), 'v2'),
    keys: {'v', 'v2'},
    arrange: (b) => _volumes(b).create('v'),
  ),
  _Operation(
    'volumes: moveTo',
    (b) => _volumes(b).moveTo('v', _volumes(b), 'v2'),
    keys: {'v', 'v2'},
    arrange: (b) => _volumes(b).create('v'),
  ),
  _Operation('materialize, shared', (b) async {
    await (await b.capabilities.materializer!.materialize('k')).dispose();
  }),
  _Operation('materialize, a private copy', (b) async {
    await (await b.capabilities.materializer!.materialize(
      'k',
      privateCopy: true,
    )).dispose();
  }),
  _Operation(
    'materialize of a missing key',
    (b) => _ignoreMissing(b.capabilities.materializer!.materialize('k9')),
    keys: {'k9'},
  ),
  _Operation('materializeStream', (b) async {
    await (await b.capabilities.materializer!.materializeStream(
      _chunks(),
      key: 'k',
    )).dispose();
  }),
  _Operation('materialize of an encrypted object, shared', (b) async {
    await (await _layer(b).capabilities.materializer!.materialize('e'))
        .dispose();
  }, keys: {'e'}),
  _Operation('materialize of an encrypted object, a private copy', (b) async {
    await (await _layer(
      b,
    ).capabilities.materializer!.materialize('e', privateCopy: true)).dispose();
  }, keys: {'e'}),
  _Operation('encrypted: read', (b) => _layer(b).read('e'), keys: {'e'}),
  _Operation(
    'encrypted: readStream',
    (b) => _layer(b).readStream('e').drain<void>(),
    keys: {'e'},
  ),
  _Operation(
    'encrypted: readRange',
    (b) => _layer(b).readRange('e', start: 1, length: 3),
    keys: {'e'},
  ),
  _Operation('encrypted: head', (b) => _layer(b).head('e'), keys: {'e'}),
  _Operation(
    'encrypted: listPage',
    (b) => _layer(b).listPage('d/', limit: 10, withInfo: true),
    keys: {'d/'},
  ),
  _Operation(
    'encrypted: write',
    (b) => _layer(b).write('e', _body),
    keys: {'e'},
  ),
  _Operation(
    'encrypted: writeStream',
    (b) => _layer(b).writeStream('e', _chunks()),
    keys: {'e'},
  ),
  _Operation('encrypted: delete', (b) => _layer(b).delete('e'), keys: {'e'}),
  _Operation(
    'encrypted: deletePrefix',
    (b) => _layer(b).deletePrefix(''),
    keys: {''},
  ),
  _Operation(
    'encrypted: copy',
    (b) => _layer(b).copy('e', 'e2'),
    keys: {'e', 'e2'},
  ),
  _Operation(
    'encrypted: replaceMetadata',
    (b) => _layer(b).replaceMetadata('e', metadata: {'a': '2'}),
    keys: {'e'},
  ),
  _Operation(
    'encrypted: clear',
    (b) => _layer(b).capabilities.clearer!.clear(),
    keys: {''},
  ),
  _Operation('a handle that ends after its backend', (b) async {
    final handle = await b.capabilities.materializer!.materialize('k');
    await b.dispose();
    await handle.dispose();
  }, keys: {'k', ''}),
  _Operation('dispose', (b) => b.dispose(), keys: {''}),
];

late String _etag;

/// A run: the disk, and the backend the operation is called on.
typedef _Run = ({_RefusingDisk disk, FileSystemBackend backend});

Future<_Run> _arranged(
  _Operation operation, {
  required bool opened,
  required bool links,
  required bool damaged,
}) async {
  final disk = _RefusingDisk()
    ..refuseHardLinks = !links
    ..holdsDescriptors = !links;
  FileSystemBackend make() => fileSystemBackendWithSeams(
    '/store',
    os: disk,
    checksum: damaged,
    verifyReads: damaged,
  );
  final first = make();
  await first.write('k', _body);
  await first.write('d/x', _body, const WriteOptions(metadata: {'a': '1'}));
  await _layer(first).write('e', _body);
  await operation.arrange?.call(first);
  if (damaged) {
    // Other bytes of the same size and time, as damage on the disk leaves.
    final facts = (await disk.statFile('/store/k'))!;
    await disk.writeFile('/store/k', _bytes('A body of some length'));
    await disk.setModified('/store/k', facts.modified);
  }
  if (opened) return (disk: disk, backend: first);
  await first.dispose();
  return (disk: disk, backend: make());
}

/// Refuses every port call of [operation] in turn and answers a line for each
/// failure that is not what a caller is promised.
Future<List<String>> _problems(
  _Operation operation, {
  required FileSystemException error,
  required bool opened,
  bool links = true,
  bool damaged = false,
}) async {
  Future<_Run> arranged() =>
      _arranged(operation, opened: opened, links: links, damaged: damaged);
  final probe = await arranged();
  final before = probe.disk.portCalls;
  try {
    await operation.act(probe.backend);
  } on CorruptedObjectError {
    // The answer for a damaged body.
  }
  final calls = probe.disk.portCalls - before;
  final problems = <String>[];
  for (var n = 1; n <= calls; n++) {
    final (:disk, :backend) = await arranged();
    disk.refuseCall(n, error);
    Object? failure;
    try {
      await operation.act(backend);
    } on Object catch (caught) {
      failure = caught;
    }
    final at = '${operation.name}, call $n of $calls (${disk.refused})';
    if (failure == null) continue;
    if (failure is! StorageError) {
      problems.add('$at: ${failure.runtimeType}');
      continue;
    }
    final key = failure.key;
    if (!operation.keys.contains(key)) {
      problems.add('$at: names the key "$key"');
    }
    final cause = switch (failure) {
      WriteError(:final cause) => cause,
      ReadError(:final cause) => cause,
      StoreOpenError(:final cause) => cause,
      _ => null,
    };
    if (failure is! CorruptedObjectError && !identical(cause, error)) {
      problems.add('$at: $failure does not carry the system\'s error');
    }
    if (error == _full &&
        (failure is WriteError || failure is StoreOpenError) &&
        failure is! StorageFullError) {
      problems.add('$at: $failure is not a StorageFullError');
    }
  }
  return problems;
}

/// The handle files on [disk].
Future<List<String>> _handleFiles(VolatileFileSystem disk) async => [
  await for (final entry in disk.listFolder('/store', recursive: true))
    if (entry.isFile && entry.path.contains('/handles/')) entry.path,
];

void registerFileSystemEveryCallTests() {
  group('no port call lets its raw error reach a caller', () {
    for (final operation in _operations) {
      test(operation.name, () async {
        expect([
          for (final opened in [true, false])
            for (final error in [_denied, _full])
              ...await _problems(operation, error: error, opened: opened),
        ], isEmpty);
      }, timeout: t(20));
    }

    test(
      'materialize where links are refused and a descriptor is held',
      () async {
        expect([
          for (final operation in _operations)
            if (operation.name.startsWith('materialize'))
              ...await _problems(
                operation,
                error: _denied,
                opened: true,
                links: false,
              ),
        ], isEmpty);
      },
    );

    for (final (error, type) in [
      (_denied, isA<StoreOpenError>()),
      (_full, isA<StorageFullError>()),
    ]) {
      test(
        'a store that cannot open, ${error.message}: a read and a write give '
        'the same error, each with its own key and the cause, and the next '
        'call opens it',
        () async {
          final calls = <String, Future<void> Function(FileSystemBackend b)>{
            'k': (b) => b.read('k'),
            'k2': (b) => b.write('k2', _body),
            'k3': (b) => b.readStream('k3').drain<void>(),
            'd/': (b) => b.listPage('d/', limit: 1),
            '': (b) => b.capabilities.clearer!.clear(),
          };
          for (final MapEntry(key: key, value: call) in calls.entries) {
            final disk = _RefusingDisk();
            final first = fileSystemBackendWithSeams('/store', os: disk);
            await first.write('k', _body);
            await first.dispose();
            final backend = fileSystemBackendWithSeams('/store', os: disk);
            disk.refuseCall(1, error);
            await expectLater(
              call(backend),
              throwsA(
                type
                    .having((e) => e.key, 'key', key)
                    .having(
                      (e) => switch (e) {
                        StoreOpenError(:final cause) => cause,
                        StorageFullError(:final cause) => cause,
                        _ => null,
                      },
                      'cause',
                      same(error),
                    ),
              ),
              reason: key,
            );
            expect(await backend.read('k'), _body);
          }
        },
      );
    }

    test('two calls that wait for one failed opening each name their own '
        'key', () async {
      final disk = _RefusingDisk();
      final first = fileSystemBackendWithSeams('/store', os: disk);
      await first.write('k', _body);
      await first.dispose();
      final backend = fileSystemBackendWithSeams('/store', os: disk);
      disk.refuseCall(1, _denied);
      final keys = await Future.wait([
        for (final key in ['a', 'b'])
          backend
              .read(key)
              .then<String?>(
                (_) => 'read',
                onError: (Object error) => (error as StoreOpenError).key,
              ),
      ]);
      expect(keys, ['a', 'b']);
    });

    for (final error in [_denied, _full]) {
      test('volumes: moveTo a store on another disk, ${error.message}: the '
          'volume is whole at one of its keys, and the sweep leaves no copy '
          'and no trash', () async {
        Future<({_RefusingDisk disk, VolumeHost from, VolumeHost to})>
        arranged() async {
          final disk = _RefusingDisk()..secondDevice = '/other';
          final from = _volumes(fileSystemBackendWithSeams('/store', os: disk));
          final to = _volumes(fileSystemBackendWithSeams('/other', os: disk));
          final made = await from.create('v') as VolumeDirectory;
          await disk.writeFile('${made.path}/data', _body);
          await to.keys('');
          return (disk: disk, from: from, to: to);
        }

        Future<List<String>> filesOf(_RefusingDisk disk, String part) async => [
          for (final root in ['/store', '/other'])
            await for (final entry in disk.listFolder(root, recursive: true))
              if (entry.isFile && entry.path.contains('/.cellar/$part/'))
                entry.path,
        ];

        final probe = await arranged();
        final before = probe.disk.portCalls;
        await probe.from.moveTo('v', probe.to, 'v2');
        final calls = probe.disk.portCalls - before;
        expect(await probe.from.keys(''), isEmpty);
        expect(await probe.to.keys(''), ['v2']);

        final cleaning = <String>{};
        for (var n = 1; n <= calls; n++) {
          final (:disk, :from, :to) = await arranged();
          disk.refuseCall(n, error);
          Object? failure;
          try {
            await from.moveTo('v', to, 'v2');
          } on Object catch (caught) {
            failure = caught;
          }
          final at = 'call $n of $calls (${disk.refused})';
          if (failure == null) {
            cleaning.add(disk.refused!.split(' ').first);
            expect(await from.keys(''), isEmpty, reason: at);
            expect(await to.keys(''), ['v2'], reason: at);
          } else {
            expect(
              failure,
              error == _full
                  ? isA<StorageError>()
                  : anyOf(
                      isA<WriteError>(),
                      isA<ReadError>(),
                      isA<StoreOpenError>(),
                    ),
              reason: at,
            );
            expect(
              (failure as StorageError).key,
              anyOf('v', 'v2', ''),
              reason: at,
            );
          }
          for (final root in ['/store', '/other']) {
            final next = fileSystemBackendWithSeams(root, os: disk);
            await next.capabilities.leftovers!.sweep();
            await next.dispose();
          }
          expect(await filesOf(disk, 'trash'), isEmpty, reason: at);
          final whole = await filesOf(disk, 'volumes');
          final kept = [
            for (final path in whole)
              if (path.endsWith('/data/data')) path,
          ];
          expect(kept, isNotEmpty, reason: at);
          // Each volume is the engine's file and the marker beside its folder.
          expect(
            whole,
            unorderedEquals([
              for (final path in kept) ...[
                path,
                path.replaceFirst(RegExp(r'data/data$'), 'made'),
              ],
            ]),
            reason: at,
          );
          for (final path in kept) {
            expect(await disk.readFile(path), _body, reason: at);
          }
        }
        expect(
          cleaning,
          contains('readFile'),
          reason:
              'the look at the mark before the trash is removed was refused',
        );
      });
    }

    for (final (name, start) in [
      (
        'readStream',
        (FileSystemBackend b) => b.readStream('k') as Stream<Object>,
      ),
      ('walk', (FileSystemBackend b) => b.walk('') as Stream<Object>),
      (
        'encrypted readStream',
        (FileSystemBackend b) => _layer(b).readStream('k') as Stream<Object>,
      ),
      (
        'encrypted walk',
        (FileSystemBackend b) => _layer(b).walk('') as Stream<Object>,
      ),
    ]) {
      test('$name of a store that does not open, listened to late, gives the '
          'error to its listener alone', () async {
        final disk = _RefusingDisk();
        final first = fileSystemBackendWithSeams('/store', os: disk);
        await first.write('k', _body);
        await first.dispose();
        disk.refuseCall(1, _denied);
        final uncaught = <Object>[];
        await runZonedGuarded(() async {
          final stream = start(fileSystemBackendWithSeams('/store', os: disk));
          // The refusal is for this opening: the encryption layer tests its
          // cipher suite before it calls the disk.
          await disk.refusal;
          // Another instance's work, long enough for the opening to have failed
          // before anything listens to the stream.
          final other = fileSystemBackendWithSeams('/store', os: disk);
          expect(await other.read('k'), _body);
          await other.dispose();
          expect(disk.refused, isNotNull);
          await expectLater(
            stream.drain<void>(),
            throwsA(isA<StoreOpenError>()),
          );
        }, (error, stack) => uncaught.add(error));
        expect(uncaught, isEmpty);
      });
    }

    test('a checked read of a damaged body', () async {
      expect([
        for (final operation in _operations)
          if (const {
            'read',
            'readStream',
            'verifier: verify',
          }.contains(operation.name))
            ...await _problems(
              operation,
              error: _denied,
              opened: true,
              damaged: true,
            ),
      ], isEmpty);
    });
  });

  group('a handle that cannot be made', () {
    final forms =
        <String, Future<MaterializedObject> Function(FileSystemBackend)>{
          'plain, shared': (b) => b.capabilities.materializer!.materialize('k'),
          'plain, a private copy': (b) =>
              b.capabilities.materializer!.materialize('k', privateCopy: true),
          'encrypted, shared': (b) =>
              _layer(b).capabilities.materializer!.materialize('e'),
          'encrypted, a private copy': (b) =>
              _layer(b).capabilities.materializer!
                  .materialize('e', privateCopy: true),
        };
    for (final MapEntry(key: name, value: make) in forms.entries) {
      test('$name: leaves no file and the object as it was', () async {
        final none = _Operation(name, (b) async {});
        Future<_Run> arranged() =>
            _arranged(none, opened: true, links: true, damaged: false);
        final probe = await arranged();
        final before = probe.disk.portCalls;
        await make(probe.backend);
        final calls = probe.disk.portCalls - before;
        for (var n = 1; n <= calls; n++) {
          final (:disk, :backend) = await arranged();
          disk.refuseCall(n, _full);
          final MaterializedObject handle;
          try {
            handle = await make(backend);
          } on StorageError {
            // Another instance's sweep takes what the failure left.
            await backend.dispose();
            final next = fileSystemBackendWithSeams('/store', os: disk);
            await next.capabilities.leftovers!.sweep();
            expect(await _handleFiles(disk), isEmpty, reason: 'call $n');
            expect(await next.read('k'), _body, reason: 'call $n');
            expect(await _layer(next).read('e'), _body, reason: 'call $n');
            continue;
          }
          await handle.dispose();
        }
      });
    }

    test('an error of the caller\'s own stream reaches the caller as it is, '
        'and leaves no file', () async {
      final (:disk, :backend) = await _arranged(
        _Operation('none', (b) async {}),
        opened: true,
        links: true,
        damaged: false,
      );
      const own = FileSystemException('the source of the caller', '/own');
      Stream<List<int>> failing() async* {
        yield _body;
        throw own;
      }

      await expectLater(
        backend.capabilities.materializer!.materializeStream(
          failing(),
          key: 'k',
        ),
        throwsA(same(own)),
      );
      expect(await _handleFiles(disk), isEmpty);
    });

    test('on a real folder that refuses new files is a WriteError', () async {
      if (Platform.isWindows) {
        markTestSkipped(
          'the folder is closed with chmod, which Windows has not',
        );
        return;
      }
      final root = await makeTempDir();
      addTearDown(() => root.delete(recursive: true));
      final backend = fileSystemBackendWithSeams('${root.path}/store');
      addTearDown(backend.dispose);
      final layer = _layer(backend);
      await layer.write('e', _body);
      final handles = Directory('${root.path}/store/.cellar/handles')
        ..createSync(recursive: true);
      Process.runSync('chmod', ['500', handles.path]);
      addTearDown(() => Process.runSync('chmod', ['700', handles.path]));
      try {
        Directory('${handles.path}/probe').createSync();
        markTestSkipped('this user writes into a folder closed to it');
        return;
      } on FileSystemException {
        // The folder refuses, as the test needs.
      }
      for (final privateCopy in [false, true]) {
        await expectLater(
          layer.capabilities.materializer!.materialize(
            'e',
            privateCopy: privateCopy,
          ),
          throwsA(
            isA<WriteError>()
                .having((e) => e.key, 'key', 'e')
                .having((e) => e.cause, 'cause', isA<FileSystemException>()),
          ),
        );
      }
      Process.runSync('chmod', ['700', handles.path]);
      final handle = await layer.capabilities.materializer!.materialize(
        'e',
      ) as MaterializedFile;
      expect(File(handle.path).readAsBytesSync(), _body);
      await handle.dispose();
      expect(await layer.read('e'), _body);
    });
  });
}
