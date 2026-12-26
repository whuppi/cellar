/// The last object under a folder leaves, by a delete or by a move, while
/// another instance writes an object with the folder's name: the write takes the
/// empty folder away between two steps of the other call. That call did what it
/// was asked, so it says so, and what it promises about a power cut holds.
library;

import 'dart:async';
import 'dart:io' show FileSystemException, OSError;
import 'dart:typed_data';

import 'package:cellar/backend.dart' show Durability, WriteError, WriteOptions;
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:cellar/src/foundation/event_loop/event_loop.dart';
import 'package:test/test.dart';

import '../../harness/step_log.dart';
import '../../harness/volatile_file_system.dart';

const _bound = Duration(seconds: 4);

final Uint8List _leaving = Uint8List.fromList([1, 2, 3]);
final Uint8List _arriving = Uint8List.fromList([9, 9]);

/// When the write of the folder's name goes on, once it has removed the folder.
enum _Then {
  /// It ends before the other call looks at the folder again.
  endsFirst,

  /// It ends before the other call's flush begins.
  endsBeforeFlush,

  /// It stands there until the test lets it go on.
  stands,
}

/// A disk that starts [writer] at a flush of [folder] by the other call and
/// stops it once it has removed that folder.
final class _Meeting extends VolatileFileSystem {
  _Meeting(this.folder, this.then, {super.windowsStyle, super.flushModel});

  final String folder;
  final _Then then;

  Future<void> Function()? writer;

  /// The error number of the flush during which the folder goes, or null for a
  /// flush that does not fail for a reason of its own.
  int? flushError;

  /// How many flushes of the folder go by before [writer] starts.
  int skip = 0;

  Completer<void>? _removed;
  final Completer<void> _goOn = Completer<void>();
  Future<void>? _writing;
  bool _due = false;

  /// Whether the folder was removed under the other call.
  bool get met => _removed?.isCompleted ?? false;

  /// Lets the write go on, and waits for its end.
  Future<void> finish() async {
    if (!_goOn.isCompleted) _goOn.complete();
    await _writing;
  }

  @override
  Future<void> flush({
    required List<String> files,
    required List<String> folders,
    required Durability level,
  }) async {
    final start = writer;
    if (start != null && folders.contains(folder) && skip-- == 0) {
      writer = null;
      _removed = Completer<void>();
      _writing = start();
      await _removed!.future.boundedStep(_bound, 'the write removes $folder');
      if (then == _Then.endsBeforeFlush) await finish();
      _due = then == _Then.endsFirst;
    }
    final code = flushError;
    if (met && code != null) {
      flushError = null;
      throw FileSystemException('flush failed', '/s', OSError('', code));
    }
    await super.flush(files: files, folders: folders, level: level);
  }

  @override
  Future<void> deleteFolder(String path, {required bool recursive}) async {
    await super.deleteFolder(path, recursive: recursive);
    if (path != folder || _removed == null || met) return;
    _removed!.complete();
    await _goOn.future;
  }

  @override
  Future<bool> folderExists(String path) async {
    if (path == folder && _due) {
      _due = false;
      await finish();
    }
    return super.folderExists(path);
  }
}

/// A disk that lists the folders of each flush that names folders alone.
final class _Counted extends VolatileFileSystem {
  final List<String> folders = [];

  @override
  Future<void> flush({
    required List<String> files,
    required List<String> folders,
    required Durability level,
  }) {
    if (files.isEmpty) this.folders.add(folders.join(' '));
    return super.flush(files: files, folders: folders, level: level);
  }
}

enum _How { delete, move }

void registerFileSystemFolderRaceTests() {
  for (final windows in [false, true]) {
    final given = windows ? r'C:\s' : '/s';
    final root = windows ? 'C:/s' : '/s';
    for (final model in FlushModel.values) {
      for (final level in Durability.values) {
        group('the last object of a folder leaves while its name is written, '
            '${windows ? 'Windows' : 'POSIX'} style, a ${model.name} disk, '
            '${level.name}:', () {
          for (final how in _How.values) {
            for (final sidecar in [true, false]) {
              // The metadata file of a moved object goes after the last flush
              // of its folder, and no write takes the folder before that.
              if (how == _How.move && sidecar) continue;
              for (final then in _Then.values) {
                test('the ${how.name} of an object '
                    '${sidecar ? 'with' : 'without'} a metadata file is told '
                    'as done, the write: ${then.name}', () async {
                  final disk = _Meeting(
                    '$root/a',
                    then,
                    windowsStyle: windows,
                    flushModel: model,
                  );
                  FileSystemBackend open() => fileSystemBackendWithSeams(
                    given,
                    os: disk,
                    durability: level,
                  );
                  final one = open();
                  final two = open();
                  await one.write('other', _arriving);
                  if (sidecar) {
                    await one.write(
                      'a/c',
                      _leaving,
                      const WriteOptions(metadata: {'m': '1'}),
                    );
                  } else {
                    await disk.createFolder('$root/a');
                    await disk.writeFile('$root/a/c', _leaving);
                  }
                  await one.exists('a/c');
                  await two.exists('a/c');
                  disk.settle();

                  disk.writer = () => two.write('a', _arriving);
                  // The body's flush, then the metadata file's.
                  if (sidecar) disk.skip = 1;
                  await (how == _How.delete
                          ? one.delete('a/c')
                          : one.capabilities.mover!.move('a/c', 'z'))
                      .boundedStep(_bound, 'the ${how.name} ends');
                  expect(disk.met, isTrue, reason: 'the folder went');

                  // What the call promised holds at a power cut right after
                  // it returned, whatever became of the folder.
                  final cut = disk.nameChanges(
                    relevant: (folder) => !folder.contains('/.cellar'),
                  );
                  for (final state in cut.states) {
                    final after = fileSystemBackendWithSeams(
                      given,
                      os: state,
                      durability: level,
                    );
                    final left = await after.exists('a/c');
                    if (left) expect(await after.read('a/c'), _leaving);
                    if (level == Durability.strict) {
                      expect(left, isFalse, reason: 'a/c came back');
                    }
                    if (how == _How.move && !left) {
                      expect(await after.read('z'), _leaving);
                    }
                  }

                  await disk.finish().boundedStep(_bound, 'the write ends');
                  expect(await one.exists('a/c'), isFalse);
                  expect(await one.read('a'), _arriving);
                  if (how == _How.move) {
                    expect(await one.read('z'), _leaving);
                  }
                });
              }
            }
          }
        });
      }
    }
  }

  test('the look for a folder that went costs an undisturbed call no '
      'flush', () async {
    final disk = _Counted();
    final store = fileSystemBackendWithSeams('/s', os: disk);
    for (final key in ['a/c', 'a/d', 'a/e', 'x/y']) {
      await store.write(key, _leaving);
    }
    disk.folders.clear();
    await store.delete('a/c');
    // The body's removal, then the metadata file's.
    expect(disk.folders, ['/s/a', '/s/a']);

    disk.folders.clear();
    await store.capabilities.mover!.move('a/d', 'a/f');
    // The destination's chain, the sidecar's folder, the chain at the end.
    expect(disk.folders, ['/s/a /s', '/s/a', '/s/a /s']);

    disk.folders.clear();
    await store.capabilities.mover!.move('a/e', 'x/z');
    expect(disk.folders, ['/s/x /s', '/s/x', '/s/x /s /s/a']);
  });

  test('a flush that fails for a reason of its own fails the delete, also when '
      'the folder went meanwhile, and is not made again', () async {
    final disk = _Meeting('/s/a', _Then.stands)..flushError = 5;
    final one = fileSystemBackendWithSeams('/s', os: disk);
    final two = fileSystemBackendWithSeams('/s', os: disk);
    await one.write('other', _arriving);
    await disk.createFolder('/s/a');
    await disk.writeFile('/s/a/c', _leaving);
    await one.exists('a/c');
    await two.exists('a/c');
    disk.writer = () => two.write('a', _arriving);
    await expectLater(one.delete('a/c'), throwsA(isA<WriteError>()));
    await disk.finish();
    expect(await two.read('a'), _arriving);
  });

  test('in a store with no format mark a first write of another instance waits '
      'for a move, and both end', () async {
    final disk = _Meeting('/s/a', _Then.stands);
    await disk.createFolder('/s/a');
    await disk.writeFile('/s/a/c', _leaving);
    final one = fileSystemBackendWithSeams('/s', os: disk);
    final two = fileSystemBackendWithSeams('/s', os: disk);
    await one.exists('a/c');
    await two.exists('a/c');

    // The move writes the mark, so it holds the volume lock to its end, and the
    // first write of the other instance asks for that lock before its body.
    Future<void>? write;
    var written = false;
    disk.beforeFlush = (path) async {
      if (path != '/s/a' || write != null) return;
      write = two.write('a', _arriving).then((_) => written = true);
      for (var i = 0; i < 50; i++) {
        await eventLoopTurn();
      }
      expect(written, isFalse);
      expect(disk.heldLockPaths, contains('/s/.cellar/locks/10'));
    };
    disk._goOn.complete();
    await one.capabilities.mover!
        .move('a/c', 'z')
        .boundedStep(_bound, 'the move ends');
    expect(write, isNotNull);
    await write!.boundedStep(_bound, 'the write ends');
    expect(await one.read('z'), _leaving);
    expect(await one.read('a'), _arriving);
  });
}
