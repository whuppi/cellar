/// A handle `FileSystemBackend.materialize` gives is a hard link of the
/// object's file: a write or a delete of the key, an eviction and a pass of
/// the sweep leave it readable until it is released, and a lease keeps its
/// folder from the sweep of another instance.
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:cellar/backend.dart' hide FileSystemBackend;
import 'package:cellar/cellar.dart';
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:cellar/src/backends/file_system/os/current_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/platform/linux/linux_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/platform/macos/macos_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/platform/windows/windows_file_system_os.dart';
import 'package:cellar/src/foundation/crc32.dart';
import 'package:cellar/src/testing/kit/list_all.dart';
import 'package:test/test.dart';

import '../../harness/file_of.dart';
import '../../harness/handle_path.dart';
import '../../harness/host_win32_calls.dart';
import '../../harness/system_path.dart';
import '../../harness/temp_dir.dart';
import '../../harness/timeouts.dart';
import '../../harness/volatile_file_system.dart';
import 'cellar_at_path.dart';

Uint8List bytes(String text) => Uint8List.fromList(text.codeUnits);

/// The names in [folder], sorted; empty when it does not exist.
List<String> _names(Directory folder) => folder.existsSync()
    ? ([
        for (final e in folder.listSync())
          e.uri.pathSegments.lastWhere((s) => s.isNotEmpty),
      ]..sort())
    : const [];

/// The real disk of the machine, on which every hard link is refused as a
/// filesystem that has none refuses it.
mixin _RefusesLinks on FileSystemOs {
  @override
  Future<void> hardLink(String existingPath, String linkPath) => Future.error(
    FileSystemException('links refused', linkPath, const OSError('EPERM', 1)),
  );
}

final class _NoLinksMacosOs extends MacosFileSystemOs with _RefusesLinks {}

final class _NoLinksLinuxOs extends LinuxFileSystemOs with _RefusesLinks {}

final class _NoLinksWindowsOs extends WindowsFileSystemOs with _RefusesLinks {
  _NoLinksWindowsOs() : super(calls: hostWin32Calls());
}

/// The port of this system, refusing links.
FileSystemOs _noLinksOs() => Platform.isWindows
    ? _NoLinksWindowsOs()
    : Platform.isMacOS
    ? _NoLinksMacosOs()
    : _NoLinksLinuxOs();

/// The real disk with its clock a year ahead: what a sweep reads as old.
mixin _YearAhead on FileSystemOs {
  @override
  DateTime now() => super.now().add(const Duration(days: 365));
}

final class _YearAheadMacosOs extends MacosFileSystemOs with _YearAhead {}

final class _YearAheadLinuxOs extends LinuxFileSystemOs with _YearAhead {}

final class _YearAheadWindowsOs extends WindowsFileSystemOs with _YearAhead {
  _YearAheadWindowsOs() : super(calls: hostWin32Calls());
}

/// The port of this system, its clock a year ahead.
FileSystemOs _yearAheadOs() => Platform.isWindows
    ? _YearAheadWindowsOs()
    : Platform.isMacOS
    ? _YearAheadMacosOs()
    : _YearAheadLinuxOs();

/// The real disk, each call of the port written to [traceLines] as one line: its
/// start, what it was, how long it took, and what it answered. The line is
/// written when the call ends, so a call that waits shows as one long `took`;
/// a call that throws writes what it threw, and throws on.
mixin _Traced on FileSystemOs {
  List<String> get traceLines;

  final DateTime _started = DateTime.now();

  String _since() => '+${DateTime.now().difference(_started).inMilliseconds}';

  /// The last two names of [path].
  String _name(String path) {
    final parts = path.split(RegExp(r'[/\\]')).where((p) => p.isNotEmpty);
    final names = parts.toList();
    return names.length <= 2
        ? names.join('/')
        : names.sublist(names.length - 2).join('/');
  }

  Future<T> _call<T>(
    String op,
    String path,
    Future<T> Function() body,
    String Function(T answer) answer,
  ) async {
    final start = DateTime.now();
    try {
      final value = await body();
      traceLines.add(
        '${_since()} $op ${_name(path)} took '
        '${DateTime.now().difference(start).inMilliseconds} ms -> '
        '${answer(value)}',
      );
      return value;
    } on Object catch (error, stack) {
      traceLines.add(
        '${_since()} $op ${_name(path)} took '
        '${DateTime.now().difference(start).inMilliseconds} ms -> '
        'threw ${error.runtimeType} ${_errorDetail(error)}',
      );
      Error.throwWithStackTrace(error, stack);
    }
  }

  @override
  Future<FileFacts?> statFile(String path) => _call(
    'stat',
    path,
    () => super.statFile(path),
    (facts) => facts == null
        ? 'null'
        : 'size=${facts.size} modified=${facts.modified.microsecondsSinceEpoch}',
  );

  @override
  Future<bool> fileExists(String path) => _call(
    'exists',
    path,
    () => super.fileExists(path),
    (answer) => '$answer',
  );

  @override
  Future<Uint8List> readFile(String path) =>
      _call('read', path, () => super.readFile(path), _readAnswer);

  @override
  Future<Uint8List> readFilePrefix(String path, {required int max}) => _call(
    'read',
    path,
    () => super.readFilePrefix(path, max: max),
    _readAnswer,
  );

  @override
  Future<Uint8List> readFileRange(
    String path, {
    required int start,
    required int length,
  }) => _call(
    'read',
    path,
    () => super.readFileRange(path, start: start, length: length),
    _readAnswer,
  );

  @override
  Future<void> deleteFile(String path) =>
      _call('delete', path, () => super.deleteFile(path), (_) => 'ok');

  @override
  Future<void> renameOver(String fromPath, String toPath) => _call(
    'rename',
    fromPath,
    () => super.renameOver(fromPath, toPath),
    (_) => 'ok',
  );

  @override
  Future<void> hardLink(String existingPath, String linkPath) => _call(
    'link',
    existingPath,
    () => super.hardLink(existingPath, linkPath),
    (_) => 'ok',
  );

  @override
  Stream<FolderEntry> listFolder(
    String path, {
    required bool recursive,
  }) async* {
    final start = DateTime.now();
    var count = 0;
    try {
      await for (final entry in super.listFolder(path, recursive: recursive)) {
        count++;
        yield entry;
      }
    } on Object catch (error, stack) {
      traceLines.add(
        '${_since()} list ${_name(path)} took '
        '${DateTime.now().difference(start).inMilliseconds} ms -> '
        'threw ${error.runtimeType} ${_errorDetail(error)}',
      );
      Error.throwWithStackTrace(error, stack);
    }
    traceLines.add(
      '${_since()} list ${_name(path)} took '
      '${DateTime.now().difference(start).inMilliseconds} ms -> $count entries',
    );
  }
}

/// What a port call answered, for a read: its length and its CRC-32.
String _readAnswer(Uint8List bytes) =>
    '${bytes.length} bytes crc=${Crc32.text(Crc32.of(bytes))}';

/// A file system error's code, message and system message, for a trace line.
String _errorDetail(Object error) {
  final fileError = error is FileSystemException ? error : null;
  final os = fileError?.osError;
  return 'code=${os?.errorCode} "${fileError?.message ?? '$error'}" '
      'os="${os?.message}"';
}

final class _TracedMacosOs extends MacosFileSystemOs with _Traced {
  _TracedMacosOs(this.traceLines);

  @override
  final List<String> traceLines;
}

final class _TracedLinuxOs extends LinuxFileSystemOs with _Traced {
  _TracedLinuxOs(this.traceLines);

  @override
  final List<String> traceLines;
}

final class _TracedWindowsOs extends WindowsFileSystemOs with _Traced {
  _TracedWindowsOs(this.traceLines) : super(calls: hostWin32Calls());

  @override
  final List<String> traceLines;
}

/// The port of this system, writing its calls to [lines].
FileSystemOs _tracedOs(List<String> lines) => Platform.isWindows
    ? _TracedWindowsOs(lines)
    : Platform.isMacOS
    ? _TracedMacosOs(lines)
    : _TracedLinuxOs(lines);

/// Every file under [folder], one line each: its path from [folder], its size
/// and its modification time in microseconds, in path order.
List<String> _snapshot(Directory folder) {
  final files = folder.listSync(recursive: true).whereType<File>().toList()
    ..sort((a, b) => a.path.compareTo(b.path));
  final lines = <String>[];
  for (final file in files) {
    final stat = file.statSync();
    final relative = file.path.substring(folder.path.length + 1);
    lines.add(
      '$relative size=${stat.size} '
      'modified=${stat.modified.microsecondsSinceEpoch}',
    );
  }
  return lines;
}

/// An eviction error in one line: its type, and for a read or a write, its
/// cause's type, message, path, code and system message.
String _errorLine(Object error) {
  final cause = switch (error) {
    ReadError(:final cause) => cause,
    WriteError(:final cause) => cause,
    _ => null,
  };
  final head = '${error.runtimeType}';
  if (cause is FileSystemException) {
    return '$head cause=${cause.runtimeType} "${cause.message}" '
        'path=${cause.path} code=${cause.osError?.errorCode} '
        'os="${cause.osError?.message}"';
  }
  return cause == null ? head : '$head cause=${cause.runtimeType} "$cause"';
}

void registerFileSystemHandleTests() {
  group('a filesystem handle', () {
    late Directory dir;
    late FileSystemBackend backend;

    Directory handles() => Directory('${dir.path}/.cellar/handles');

    Directory instanceOf(FileSystemBackend of, MaterializedObject handle) =>
        File(handle.path).parent.parent;

    setUp(() async {
      dir = await makeTempDir('handle_');
      addTearDown(() => dir.delete(recursive: true));
      backend = FileSystemBackend(dir.path);
      addTearDown(backend.dispose);
    });

    test('lies under the handles folder, named as the key, and reads the '
        'object', () async {
      await backend.write('doc/a.bin', bytes('first version'));
      final handle = await backend.capabilities.materializer!.materialize(
        'doc/a.bin',
      );
      addTearDown(handle.dispose);

      expect(
        handle.path,
        startsWith(systemPath('${dir.path}/.cellar/handles/')),
      );
      expect(handle.path, isNot(systemPath('${dir.path}/doc/a.bin')));
      expect(handle.path, endsWith(systemPath('/a.bin')));
      expect(handle.isSnapshot, isTrue);
      expect(await File(handle.path).readAsBytes(), bytes('first version'));
    });

    test('keeps the first version when the key is overwritten', () async {
      await backend.write('doc/a.bin', bytes('first version'));
      final handle = await backend.capabilities.materializer!.materialize(
        'doc/a.bin',
      );
      addTearDown(handle.dispose);
      await backend.write('doc/a.bin', bytes('second'));

      expect(await File(handle.path).readAsBytes(), bytes('first version'));
      expect(await backend.read('doc/a.bin'), bytes('second'));
    });

    test('keeps the first version when the key is deleted', () async {
      await backend.write('doc/a.bin', bytes('first version'));
      final handle = await backend.capabilities.materializer!.materialize(
        'doc/a.bin',
      );
      addTearDown(handle.dispose);
      await backend.delete('doc/a.bin');

      expect(await File(handle.path).readAsBytes(), bytes('first version'));
      expect(await backend.head('doc/a.bin'), isNull);
    });

    test('stays readable when a lifecycle pass evicts the key', () async {
      // One list for everything the test can say: the port's calls, the
      // callbacks and the snapshots. It is printed only when the test fails.
      final lines = <String>[];
      final evictionErrors = <String>[];
      final cellar = cellarAtPath(
        dir.path,
        name: 'handles',
        buckets: {
          'cache': BucketConfig(
            lifecycle: Lifecycle(
              maxBytes: 12,
              runInterval: const Duration(days: 30),
              onEvicted: (eviction) => lines.add(
                'evicted ${eviction.entry.key} reason=${eviction.reason.name} '
                'modified=${eviction.entry.lastModified.microsecondsSinceEpoch} '
                'bytes=${eviction.entry.storedBytes}',
              ),
            ),
          ),
        },
        defaultBucket: 'cache',
        onLifecycleError: (failure) {
          evictionErrors.add(
            '${failure.bucket}/${failure.key}: ${failure.error}',
          );
          lines.add(
            'error ${failure.bucket}/${failure.key}: ${_errorLine(failure.error)}',
          );
        },
        os: _tracedOs(lines),
      );
      await cellar.open();
      addTearDown(cellar.disposeWithBackends);
      await cellar.write('old', bytes('0123456789'));
      final handle = fileOf(await cellar.materialize('old'));
      addTearDown(handle.dispose);

      lines.add('snapshot before');
      lines.addAll(_snapshot(dir));
      lines.add('pass begins');
      final began = DateTime.now();
      await cellar.shrinkTo(0);
      lines.add(
        'pass ends after ${DateTime.now().difference(began).inMilliseconds} ms',
      );
      lines.add('snapshot after');
      lines.addAll(_snapshot(dir));
      printOnFailure(lines.join('\n'));

      expect(evictionErrors, isEmpty, reason: 'the pass reported an error');
      expect(await cellar.listKeys(''), isEmpty);
      expect(await File(handle.path).readAsBytes(), bytes('0123456789'));
    });

    test('release removes the link and its folder, the last release the '
        'instance folder, and a later materialize works', () async {
      await backend.write('k', bytes('one'));
      final handle = await backend.capabilities.materializer!.materialize('k');
      final folder = File(handle.path).parent;
      final instance = folder.parent;
      // The lease is gone (plan A8, group 2): the instance folder holds only
      // the handle's folder, named 0.
      expect(_names(instance), unorderedEquals(['0']));

      await handle.dispose();

      expect(File(handle.path).existsSync(), isFalse);
      expect(folder.existsSync(), isFalse);
      expect(instance.existsSync(), isFalse);
      expect(await backend.read('k'), bytes('one'));

      final again = await backend.capabilities.materializer!.materialize('k');
      expect(await File(again.path).readAsBytes(), bytes('one'));
      await again.dispose();
      expect(_names(handles()), isEmpty);
    });

    test('two handles of one key release independently', () async {
      await backend.write('k', bytes('one'));
      final first = await backend.capabilities.materializer!.materialize('k');
      final second = await backend.capabilities.materializer!.materialize('k');
      expect(first.path, isNot(second.path));

      await first.dispose();

      expect(File(first.path).existsSync(), isFalse);
      expect(await File(second.path).readAsBytes(), bytes('one'));
      expect(instanceOf(backend, second).existsSync(), isTrue);
      await second.dispose();
      expect(instanceOf(backend, second).existsSync(), isFalse);
    });

    test('a missing key throws ObjectNotFoundError and leaves no folder '
        'behind', () async {
      await expectLater(
        backend.capabilities.materializer!.materialize('none'),
        throwsA(isA<ObjectNotFoundError>()),
      );
      await expectLater(
        backend.capabilities.materializer!.materialize(
          'none',
          privateCopy: true,
        ),
        throwsA(isA<ObjectNotFoundError>()),
      );
      expect(handles().existsSync(), isFalse);
    });

    test(
      'listings and the stored bytes do not see the handles folder',
      () async {
        await backend.write('a/one', bytes('1111'));
        await backend.write('b', bytes('22'));
        Future<(List<String>, List<String>, int)> seen() async {
          final listed = [for (final i in await backend.list('')) i.key]
            ..sort();
          final paged = <String>[];
          var total = 0;
          String? cursor;
          do {
            final page = await backend.listPage('', cursor: cursor, limit: 1);
            for (final entry in page.entries) {
              paged.add(entry.key);
              total += entry.storedBytes;
            }
            cursor = page.cursor;
          } while (cursor != null);
          return (listed, paged..sort(), total);
        }

        final before = await seen();
        final reports = <StoredBytesReport>[];
        addTearDown(backend.capabilities.storedBytes!.listen(reports.add));
        final handle = await backend.capabilities.materializer!.materialize(
          'a/one',
        );
        addTearDown(handle.dispose);

        final after = await seen();
        expect(after.$1, before.$1);
        expect(after.$2, before.$2);
        expect(after.$3, before.$3);
        expect(before.$1, ['a/one', 'b']);
        expect(before.$2, ['a/one', 'b']);
        expect(before.$3, 6);
        expect(reports, isEmpty);
      },
    );

    test('privateCopy copies into the handles folder, the copy changes alone, '
        'release removes it', () async {
      await backend.write('k', bytes('object'));
      final copy = await backend.capabilities.materializer!.materialize(
        'k',
        privateCopy: true,
      );

      expect(copy.path, startsWith(systemPath('${dir.path}/.cellar/handles/')));
      expect(copy.isSnapshot, isTrue);
      expect(await File(copy.path).readAsBytes(), bytes('object'));
      await File(copy.path).writeAsBytes(bytes('changed'));
      expect(await backend.read('k'), bytes('object'));

      await copy.dispose();

      expect(File(copy.path).existsSync(), isFalse);
      expect(handles().listSync(), isEmpty);
      expect(await backend.read('k'), bytes('object'));
    });

    test('with no hard links the handle is the object itself, once told, '
        'and no folder is left', () async {
      final disk = VolatileFileSystem()..refuseHardLinks = true;
      final notices = <String>[];
      final plain = fileSystemBackendWithSeams(
        '/store',
        os: disk,
        onNotice: (notice) => notices.add(notice.message),
      );
      addTearDown(plain.dispose);
      await plain.write('doc/a.bin', bytes('object'));

      final first = await plain.capabilities.materializer!.materialize(
        'doc/a.bin',
      );
      final second = await plain.capabilities.materializer!.materialize(
        'doc/a.bin',
      );

      expect(first.path, '/store/doc/a.bin');
      expect(second.path, '/store/doc/a.bin');
      expect(first.isSnapshot, isFalse);
      expect(notices, hasLength(1));
      await first.dispose();
      await second.dispose();
      expect(await plain.read('doc/a.bin'), bytes('object'));
      final left = [
        if (await disk.folderExists('/store/.cellar/handles'))
          await for (final e in disk.listFolder(
            '/store/.cellar/handles',
            recursive: true,
          ))
            e.path,
      ];
      expect(left, isEmpty, reason: 'no folder, no lease, no timer');
    });

    group('the sweep', () {
      /// Makes the instance folder [name] with one handle in it. Its owner is
      /// alive when [live]: the owner's lock is held here, as a running instance
      /// holds it; otherwise the owner is gone: its owner file is there, unlocked.
      Future<File> plant(String name, {required bool live}) async {
        final instance = Directory('${dir.path}/.cellar/handles/$name')
          ..createSync(recursive: true);
        final link = File('${instance.path}/0/f')
          ..createSync(recursive: true)
          ..writeAsBytesSync(bytes('planted'));
        final owners = Directory('${dir.path}/.cellar/owners')
          ..createSync(recursive: true);
        if (live) {
          final lock = await currentFileSystemOs().lockFile(
            '${owners.path}/$name',
          );
          addTearDown(lock.release);
        } else {
          File('${owners.path}/$name').writeAsBytesSync(const []);
        }
        return link;
      }

      test('removes a gone instance with its links, keeps a live one and its '
          'own', () async {
        await backend.write('k', bytes('object'));
        final other = FileSystemBackend(dir.path);
        addTearDown(other.dispose);
        final own = await other.capabilities.materializer!.materialize('k');
        addTearDown(own.dispose);
        final gone = await plant('0000000000000001', live: false);
        final live = await plant('0000000000000002', live: true);

        await other.capabilities.leftovers!.sweep();

        expect(gone.parent.parent.existsSync(), isFalse);
        expect(live.existsSync(), isTrue);
        expect(
          await File(own.path).readAsBytes(),
          bytes('object'),
          reason: 'an object never sweeps its own instance',
        );
      });

      test('removes a gone instance folder whatever its age', () async {
        final link = await plant('0000000000000003', live: false);
        final instance = link.parent.parent;
        await link.setLastModified(
          DateTime.now().subtract(const Duration(days: 365)),
        );
        final sweeper = fileSystemBackendWithSeams(
          dir.path,
          os: _yearAheadOs(),
        );
        addTearDown(sweeper.dispose);

        await sweeper.capabilities.leftovers!.sweep();

        expect(instance.existsSync(), isFalse);
      });

      test(
        'keeps the folder of a live instance, however old it looks',
        () async {
          final link = await plant('0000000000000004', live: true);
          await link.setLastModified(
            DateTime.now().subtract(const Duration(days: 365)),
          );
          final sweeper = fileSystemBackendWithSeams(
            dir.path,
            os: _yearAheadOs(),
          );
          addTearDown(sweeper.dispose);

          await sweeper.capabilities.leftovers!.sweep();

          expect(link.existsSync(), isTrue);
        },
      );
    });

    test('dispose leaves a held handle readable, and the handle folder goes '
        'with the last release', () async {
      await backend.write('k', bytes('object'));
      final handle = await backend.capabilities.materializer!.materialize('k');

      await backend.dispose();

      expect(await File(handle.path).readAsBytes(), bytes('object'));
      await handle.dispose();
      expect(instanceOf(backend, handle).existsSync(), isFalse);
    });

    test('two backend objects on one folder hold handles of one key in '
        'instance folders of their own', () async {
      final other = FileSystemBackend(dir.path);
      addTearDown(other.dispose);
      await backend.write('k', bytes('object'));
      final mine = await backend.capabilities.materializer!.materialize('k');
      final theirs = await other.capabilities.materializer!.materialize('k');

      expect(
        instanceOf(backend, mine).path,
        isNot(instanceOf(other, theirs).path),
      );
      expect(_names(handles()), hasLength(2));

      await mine.dispose();

      expect(await File(theirs.path).readAsBytes(), bytes('object'));
      await theirs.dispose();
      expect(_names(handles()), isEmpty);
    });

    test(
      'another handle without delete sharing stops neither '
      'a write nor a delete of the key, nor the release',
      () async {
        await backend.write('k', bytes('first'));
        final handle = await backend.capabilities.materializer!.materialize(
          'k',
        );
        // A handle of this process opened as dart:io opens every file: with no
        // delete sharing, the same as a program that holds it.
        RandomAccessFile? opened;
        addTearDown(() => opened?.close());
        final holder = opened = await File(handle.path).open();

        await backend.write('k', bytes('second'));
        await backend.delete('k');
        expect(await backend.head('k'), isNull);
        await handle.dispose();

        expect(
          await holder.readByte(),
          102,
          reason: 'the holder reads "first"',
        );
      },
      testOn: 'windows',
      timeout: t(30),
    );
  });

  group('a filesystem handle where no hard link is made', () {
    late Directory dir;
    late FileSystemBackend backend;
    late List<String> notices;

    setUp(() async {
      dir = await makeTempDir('handle_nolinks_');
      addTearDown(() => dir.delete(recursive: true));
      notices = [];
      backend = fileSystemBackendWithSeams(
        dir.path,
        os: _noLinksOs(),
        onNotice: (notice) => notices.add(notice.message),
      );
      addTearDown(backend.dispose);
    });

    group('and a descriptor has a path of its own', () {
      test('is the path of a descriptor, a snapshot of the object, and '
          'tells nothing', () async {
        await backend.write('doc/a.bin', bytes('first version'));
        final handle = await backend.capabilities.materializer!.materialize(
          'doc/a.bin',
        );
        addTearDown(handle.dispose);

        expect(handle.path, startsWith('/proc/'));
        expect(handle.isSnapshot, isTrue);
        expect(await File(handle.path).readAsBytes(), bytes('first version'));
        expect(notices, isEmpty);
      });

      test('keeps the first version when the key is overwritten', () async {
        await backend.write('doc/a.bin', bytes('first version'));
        final handle = await backend.capabilities.materializer!.materialize(
          'doc/a.bin',
        );
        addTearDown(handle.dispose);
        await backend.write('doc/a.bin', bytes('second'));

        expect(await File(handle.path).readAsBytes(), bytes('first version'));
        expect(await backend.read('doc/a.bin'), bytes('second'));
      });

      test('keeps the first version when the key is deleted', () async {
        await backend.write('doc/a.bin', bytes('first version'));
        final handle = await backend.capabilities.materializer!.materialize(
          'doc/a.bin',
        );
        addTearDown(handle.dispose);
        await backend.delete('doc/a.bin');

        expect(await File(handle.path).readAsBytes(), bytes('first version'));
      });

      test('cannot be opened after release, and a second release does '
          'nothing', () async {
        await backend.write('doc/a.bin', bytes('object'));
        final handle = await backend.capabilities.materializer!.materialize(
          'doc/a.bin',
        );
        await handle.dispose();

        await expectLater(
          File(handle.path).readAsBytes(),
          throwsA(isA<FileSystemException>()),
        );
        await handle.dispose();
      });

      test('two handles of one key have different paths and release '
          'independently', () async {
        await backend.write('doc/a.bin', bytes('object'));
        final first = await backend.capabilities.materializer!.materialize(
          'doc/a.bin',
        );
        final second = await backend.capabilities.materializer!.materialize(
          'doc/a.bin',
        );
        addTearDown(second.dispose);

        expect(first.path, isNot(second.path));
        await first.dispose();
        expect(await File(second.path).readAsBytes(), bytes('object'));
      });

      test('a missing key throws ObjectNotFoundError', () async {
        await expectLater(
          backend.capabilities.materializer!.materialize('doc/none.bin'),
          throwsA(isA<ObjectNotFoundError>()),
        );
      });

      test('leaves no folder under the handles folder', () async {
        await backend.write('doc/a.bin', bytes('object'));
        final handle = await backend.capabilities.materializer!.materialize(
          'doc/a.bin',
        );
        addTearDown(handle.dispose);

        final handles = Directory('${dir.path}/.cellar/handles');
        expect(
          handles.existsSync()
              ? handles.listSync()
              : const <FileSystemEntity>[],
          isEmpty,
        );
      });
    }, testOn: 'linux');

    group('and a descriptor has no path of its own', () {
      test('is the object itself, told once for two calls', () async {
        await backend.write('doc/a.bin', bytes('object'));
        final first = await backend.capabilities.materializer!.materialize(
          'doc/a.bin',
        );
        final second = await backend.capabilities.materializer!.materialize(
          'doc/a.bin',
        );

        expect(first.path, systemPath('${dir.path}/doc/a.bin'));
        expect(second.path, systemPath('${dir.path}/doc/a.bin'));
        expect(first.isSnapshot, isFalse);
        expect(notices, hasLength(1));
        await first.dispose();
        await second.dispose();
      });
    }, testOn: 'mac-os || windows');
  });
}
