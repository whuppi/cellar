/// A handle `FileSystemBackend.materialize` gives is a hard link of the
/// object's file: a write or a delete of the key, an eviction and a pass of
/// the sweep leave it readable until it is released, and a lease keeps its
/// folder from the sweep of another instance.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cellar/cellar.dart';
import 'package:cellar/cellar_lowlevel.dart' hide FileSystemBackend;
import 'package:cellar/src/backends/file_system/file_system_backend_native.dart';
import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/windows_file_system_os.dart';
import 'package:test/test.dart';

import '../../harness/file_of.dart';
import '../../harness/system_path.dart';
import '../../harness/temp_dir.dart';
import '../../harness/timeouts.dart';
import '../../harness/volatile_file_system.dart';

Uint8List bytes(String text) => Uint8List.fromList(text.codeUnits);

/// How long a poll waits for its condition.
const Duration _bound = Duration(seconds: 4);

/// Polls until [condition] holds, for at most [_bound].
Future<void> _until(Future<bool> Function() condition, String what) async {
  final stop = DateTime.now().add(_bound);
  while (!await condition()) {
    if (DateTime.now().isAfter(stop)) fail('timed out waiting until $what');
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

/// The names in [folder], sorted; empty when it does not exist.
List<String> _names(Directory folder) => folder.existsSync()
    ? ([
        for (final e in folder.listSync())
          e.uri.pathSegments.lastWhere((s) => s.isNotEmpty),
      ]..sort())
    : const [];

/// A PowerShell process that holds [path] open for reading with no delete
/// sharing. It prints `open` once it has the handle; when the file [release]
/// appears it prints the first byte it reads through the handle, closes it
/// and exits.
Future<Process> _holdWithoutDeleteSharing(
  String path, {
  required String release,
}) => Process.start('powershell', [
  '-NoProfile',
  '-Command',
  [
    "\$f = [IO.File]::Open('$path', 'Open', 'Read', 'ReadWrite')",
    "[Console]::Out.WriteLine('open')",
    "while (-not (Test-Path '$release')) { Start-Sleep -Milliseconds 20 }",
    r'[Console]::Out.WriteLine($f.ReadByte())',
    r'$f.Close()',
  ].join('; '),
]);

/// The real disk of the machine, on which every hard link is refused as a
/// filesystem that has none refuses it.
mixin _RefusesLinks on FileSystemOs {
  @override
  Future<void> hardLink(String existingPath, String linkPath) => Future.error(
    FileSystemException('links refused', linkPath, const OSError('EPERM', 1)),
  );
}

final class _NoLinksPosixOs extends DefaultFileSystemOs with _RefusesLinks {}

final class _NoLinksWindowsOs extends WindowsFileSystemOs with _RefusesLinks {}

/// The port of this system, refusing links.
FileSystemOs _noLinksOs() =>
    Platform.isWindows ? _NoLinksWindowsOs() : _NoLinksPosixOs();

void registerFileSystemHandleTests() {
  group('a filesystem handle', () {
    late Directory dir;
    late FileSystemBackend backend;

    Directory handles() => Directory('${dir.path}/.cellar/handles');

    Directory instanceOf(FileSystemBackend of, MaterializedFile handle) =>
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
      final handle = await backend.materialize('doc/a.bin');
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
      final handle = await backend.materialize('doc/a.bin');
      addTearDown(handle.dispose);
      await backend.write('doc/a.bin', bytes('second'));

      expect(await File(handle.path).readAsBytes(), bytes('first version'));
      expect(await backend.read('doc/a.bin'), bytes('second'));
    });

    test('keeps the first version when the key is deleted', () async {
      await backend.write('doc/a.bin', bytes('first version'));
      final handle = await backend.materialize('doc/a.bin');
      addTearDown(handle.dispose);
      await backend.delete('doc/a.bin');

      expect(await File(handle.path).readAsBytes(), bytes('first version'));
      expect(await backend.head('doc/a.bin'), isNull);
    });

    test('stays readable when a lifecycle pass evicts the key', () async {
      final cellar = Cellar.atPath(
        dir.path,
        name: 'handles',
        buckets: {
          'cache': const BucketConfig(
            lifecycle: Lifecycle(maxBytes: 12, runInterval: Duration(days: 30)),
          ),
        },
        defaultBucket: 'cache',
      );
      await cellar.open();
      addTearDown(cellar.dispose);
      await cellar.write('old', bytes('0123456789'));
      File('${dir.path}/cache/old').setLastModifiedSync(DateTime.utc(2020));
      await cellar.write('new', bytes('abcdefghij'));
      final handle = fileOf(await cellar.materialize('old'));
      addTearDown(handle.dispose);

      await cellar.runLifecycle();

      expect(await cellar.listKeys(''), ['new']);
      expect(await File(handle.path).readAsBytes(), bytes('0123456789'));
    });

    test('release removes the link and its folder, the last release the '
        'instance folder, and a later materialize works', () async {
      await backend.write('k', bytes('one'));
      final handle = await backend.materialize('k');
      final folder = File(handle.path).parent;
      final instance = folder.parent;
      expect(_names(instance), unorderedEquals(['lease', '0']));

      await handle.dispose();

      expect(File(handle.path).existsSync(), isFalse);
      expect(folder.existsSync(), isFalse);
      expect(instance.existsSync(), isFalse);
      expect(await backend.read('k'), bytes('one'));

      final again = await backend.materialize('k');
      expect(await File(again.path).readAsBytes(), bytes('one'));
      await again.dispose();
      expect(_names(handles()), isEmpty);
    });

    test('two handles of one key release independently', () async {
      await backend.write('k', bytes('one'));
      final first = await backend.materialize('k');
      final second = await backend.materialize('k');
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
        backend.materialize('none'),
        throwsA(isA<ObjectNotFoundError>()),
      );
      await expectLater(
        backend.materialize('none', exclusive: true),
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
        final handle = await backend.materialize('a/one');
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

    test('exclusive copies into the handles folder, the copy changes alone, '
        'release removes it', () async {
      await backend.write('k', bytes('object'));
      final copy = await backend.materialize('k', exclusive: true);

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
      final plain = FileSystemBackend(
        '/store',
        os: disk,
        onNotice: notices.add,
      );
      addTearDown(plain.dispose);
      await plain.write('doc/a.bin', bytes('object'));

      final first = await plain.materialize('doc/a.bin');
      final second = await plain.materialize('doc/a.bin');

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
      final old = DateTime.now().subtract(const Duration(days: 2));

      /// Makes the instance folder [name] with one handle in it and, with
      /// [lease], a lease whose time is [leaseTime].
      File plant(String name, {bool lease = true, DateTime? leaseTime}) {
        final instance = Directory('${dir.path}/.cellar/handles/$name')
          ..createSync(recursive: true);
        final link = File('${instance.path}/0/f')
          ..createSync(recursive: true)
          ..writeAsBytesSync(bytes('planted'));
        if (lease) {
          File('${instance.path}/lease')
            ..writeAsBytesSync(const [])
            ..setLastModifiedSync(leaseTime ?? DateTime.now());
        }
        return link;
      }

      test('removes an old instance with its links, keeps a fresh one and '
          'its own', () async {
        await backend.write('k', bytes('object'));
        final other = FileSystemBackend(dir.path);
        addTearDown(other.dispose);
        final own = await other.materialize('k');
        addTearDown(own.dispose);
        File('${instanceOf(other, own).path}/lease').setLastModifiedSync(old);
        final stale = plant('0000000000000001', leaseTime: old);
        final fresh = plant('0000000000000002');

        await other.sweepTombstones();

        expect(stale.existsSync(), isFalse);
        expect(stale.parent.parent.existsSync(), isFalse);
        expect(fresh.existsSync(), isTrue);
        expect(
          await File(own.path).readAsBytes(),
          bytes('object'),
          reason: 'an object never sweeps its own instance',
        );
      });

      test('removes an old instance folder that has no lease', () async {
        final link = plant('0000000000000003', lease: false);
        final instance = link.parent.parent;
        final touched = Platform.isWindows
            ? await Process.run('powershell', [
                '-NoProfile',
                '-Command',
                "(Get-Item '${instance.path}').LastWriteTime = '2020-01-01'",
              ])
            : await Process.run('touch', ['-t', '202001010000', instance.path]);
        expect(touched.exitCode, 0, reason: '${touched.stderr}');

        await backend.sweepTombstones();

        expect(instance.existsSync(), isFalse);
      });

      test('leaves an instance folder that has no lease and is new', () async {
        final link = plant('0000000000000004', lease: false);

        await backend.sweepTombstones();

        expect(link.existsSync(), isTrue);
      });
    });

    test('the lease is touched while a handle is held', () async {
      final period = FileSystemBackend.handleLeasePeriod;
      FileSystemBackend.handleLeasePeriod = const Duration(milliseconds: 20);
      addTearDown(() => FileSystemBackend.handleLeasePeriod = period);
      await backend.write('k', bytes('object'));
      final handle = await backend.materialize('k');
      final lease = File('${instanceOf(backend, handle).path}/lease');
      final hourAgo = DateTime.now().subtract(const Duration(hours: 1));
      lease.setLastModifiedSync(hourAgo);

      await _until(
        () async => lease.lastModifiedSync().isAfter(hourAgo),
        'the lease is touched',
      );

      await handle.dispose();
      expect(lease.existsSync(), isFalse);
    });

    test('dispose leaves a held handle readable and stops the lease', () async {
      final period = FileSystemBackend.handleLeasePeriod;
      FileSystemBackend.handleLeasePeriod = const Duration(milliseconds: 20);
      addTearDown(() => FileSystemBackend.handleLeasePeriod = period);
      await backend.write('k', bytes('object'));
      final handle = await backend.materialize('k');
      final lease = File('${instanceOf(backend, handle).path}/lease');
      final hourAgo = DateTime.now().subtract(const Duration(hours: 1));
      lease.setLastModifiedSync(hourAgo);

      await backend.dispose();
      await Future<void>.delayed(const Duration(milliseconds: 200));

      expect(await File(handle.path).readAsBytes(), bytes('object'));
      expect(lease.lastModifiedSync().isAfter(hourAgo), isFalse);
      await handle.dispose();
      expect(instanceOf(backend, handle).existsSync(), isFalse);
    });

    test('two backend objects on one folder hold handles of one key in '
        'instance folders of their own', () async {
      final other = FileSystemBackend(dir.path);
      addTearDown(other.dispose);
      await backend.write('k', bytes('object'));
      final mine = await backend.materialize('k');
      final theirs = await other.materialize('k');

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
      'a program that holds the handle without delete sharing stops neither '
      'a write nor a delete of the key, nor the release',
      () async {
        await backend.write('k', bytes('first'));
        final handle = await backend.materialize('k');
        final release = '${dir.path}\\release';
        final holder = await _holdWithoutDeleteSharing(
          handle.path,
          release: release,
        );
        addTearDown(holder.kill);
        final said = StreamIterator(
          holder.stdout.transform(utf8.decoder).transform(const LineSplitter()),
        );
        expect(await said.moveNext(), isTrue);
        expect(said.current, 'open');

        await backend.write('k', bytes('second'));
        await backend.delete('k');
        expect(await backend.head('k'), isNull);
        await handle.dispose();

        await File(release).writeAsBytes([]);
        expect(await said.moveNext(), isTrue);
        expect(said.current, '102', reason: 'the holder reads "first"');
        expect(await holder.exitCode, 0);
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
      backend = FileSystemBackend(
        dir.path,
        os: _noLinksOs(),
        onNotice: notices.add,
      );
      addTearDown(backend.dispose);
    });

    group('and a descriptor has a path of its own', () {
      test('is the path of a descriptor, a snapshot of the object, and '
          'tells nothing', () async {
        await backend.write('doc/a.bin', bytes('first version'));
        final handle = await backend.materialize('doc/a.bin');
        addTearDown(handle.dispose);

        expect(handle.path, startsWith('/proc/'));
        expect(handle.isSnapshot, isTrue);
        expect(await File(handle.path).readAsBytes(), bytes('first version'));
        expect(notices, isEmpty);
      });

      test('keeps the first version when the key is overwritten', () async {
        await backend.write('doc/a.bin', bytes('first version'));
        final handle = await backend.materialize('doc/a.bin');
        addTearDown(handle.dispose);
        await backend.write('doc/a.bin', bytes('second'));

        expect(await File(handle.path).readAsBytes(), bytes('first version'));
        expect(await backend.read('doc/a.bin'), bytes('second'));
      });

      test('keeps the first version when the key is deleted', () async {
        await backend.write('doc/a.bin', bytes('first version'));
        final handle = await backend.materialize('doc/a.bin');
        addTearDown(handle.dispose);
        await backend.delete('doc/a.bin');

        expect(await File(handle.path).readAsBytes(), bytes('first version'));
      });

      test('cannot be opened after release, and a second release does '
          'nothing', () async {
        await backend.write('doc/a.bin', bytes('object'));
        final handle = await backend.materialize('doc/a.bin');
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
        final first = await backend.materialize('doc/a.bin');
        final second = await backend.materialize('doc/a.bin');
        addTearDown(second.dispose);

        expect(first.path, isNot(second.path));
        await first.dispose();
        expect(await File(second.path).readAsBytes(), bytes('object'));
      });

      test('a missing key throws ObjectNotFoundError', () async {
        await expectLater(
          backend.materialize('doc/none.bin'),
          throwsA(isA<ObjectNotFoundError>()),
        );
      });

      test('leaves no folder under the handles folder', () async {
        await backend.write('doc/a.bin', bytes('object'));
        final handle = await backend.materialize('doc/a.bin');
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
        final first = await backend.materialize('doc/a.bin');
        final second = await backend.materialize('doc/a.bin');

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
