// vm-only: the open sweep's rule for write temps and mark temps, over a
// VolatileFileSystem. A temp is removed only when its owner file exists and no
// lock holds it; an instance takes its owner file before it makes any temp.
library;

import 'dart:io' show FileSystemException;
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/src/backends/file_system/file_system_backend_native.dart'
    show fileSystemBackendWithSeams, fileSystemOwnerOfName;
import 'package:cellar/src/backends/file_system/format/file_system_format.dart'
    show formatMarkName, formatMarkTempName;
import 'package:test/test.dart';

import '../../harness/timeouts.dart';
import '../../harness/volatile_file_system.dart';

/// The base folder and the style of the run, set by [setUp] of each group.
String _base = '/s/default';
bool _windows = false;

/// The base as the backend writes it: the cellar form of [_base].
String get _cellarBase =>
    VolatileFileSystem(windowsStyle: _windows).baseOf(_base);

String get _reserved => '$_cellarBase/.cellar';
String get _owners => '$_reserved/owners';
const String _deadOwner = '0123456789abcdef';

/// The disk records, for each write of a format mark temp, whether the owner
/// file of the writing instance already existed.
final class _RecordingDisk extends VolatileFileSystem {
  _RecordingDisk(this.ownerFile) : super(windowsStyle: _windows);

  final String ownerFile;
  final List<bool> ownerFirst = [];

  @override
  Future<void> writeFile(String path, Uint8List bytes) async {
    if (path.startsWith('$_reserved/$formatMarkName.') &&
        path.endsWith('.tmp')) {
      ownerFirst.add(await fileExists(ownerFile));
    }
    await super.writeFile(path, bytes);
  }
}

/// Runs the backend's first operation, which opens it and runs the open sweep.
Future<void> _open(StorageBackend backend) async {
  await backend.head('nothing');
}

/// Every temp of [state] has its owner's file on that disk: a power cut left
/// the temp only with its owner present.
/// Returns how many temps it checked.
Future<int> _expectTempsOwned(VolatileFileSystem state, String at) async {
  if (!await state.folderExists(_base)) return 0;
  final entries = await state.listFolder(_base, recursive: true).toList();
  var checked = 0;
  for (final entry in entries) {
    if (!entry.isFile) continue;
    final name = entry.path.split('/').last;
    final String? owner;
    if (name.contains('.cellar_write.')) {
      owner = fileSystemOwnerOfName(name);
    } else {
      owner = formatMarkTempName.firstMatch(name)?.group(1);
      if (owner == null) continue;
    }
    checked++;
    expect(owner, isNotNull, reason: '$at: temp ${entry.path} has no owner');
    expect(
      await state.fileExists('$_owners/$owner'),
      isTrue,
      reason: '$at: temp ${entry.path} survives without its owner file',
    );
  }
  return checked;
}

Uint8List _text(String text) => Uint8List.fromList(text.codeUnits);

/// Registers the owner-temps battery in the style given: the base and the disks
/// of every test follow it.
void runOwnerTempsBattery({bool windowsStyle = false}) {
  final style = windowsStyle ? 'Windows style' : 'POSIX style';
  group('owner temps, $style', () {
    setUp(() {
      _base = windowsStyle ? r'C:\Users\x\s\default' : '/s/default';
      _windows = windowsStyle;
    });
    _ownerTemps();
  });
}

void _ownerTemps() {
  group('a power cut during a first write', () {
    test('no state leaves a temp without its owner file', () async {
      const ownerId = 'aaaaaaaaaaaaaaaa';
      final bytes = Uint8List.fromList([1, 2, 3]);
      final counting = VolatileFileSystem(windowsStyle: _windows);
      counting.settle();
      final probed = fileSystemBackendWithSeams(
        _base,
        os: counting,
        ownerId: ownerId,
      );
      addTearDown(() => probed.dispose());
      await probed.write('k', bytes);
      final points = counting.mutations;
      expect(points, greaterThan(0));
      var temps = 0;
      for (var kill = 1; kill <= points; kill++) {
        final disk = VolatileFileSystem(windowsStyle: _windows);
        disk.settle();
        final backend = fileSystemBackendWithSeams(
          _base,
          os: disk,
          ownerId: ownerId,
        );
        disk.failAt(kill);
        await expectLater(
          backend.write('k', bytes),
          throwsA(isA<SimulatedCrash>()),
          reason: 'the write survived a kill at mutation $kill of $points',
        );
        for (final state in disk.crashStates()) {
          temps += await _expectTempsOwned(
            state,
            'a power cut at mutation $kill',
          );
        }
      }
      expect(temps, greaterThan(0), reason: 'no crash state held a temp');
    }, timeout: t(60));
  });

  group('a failed first write does not stop the instance', () {
    const ownerId = 'bbbbbbbbbbbbbbbb';

    test(
      'after a failure at any mutation of the first write, the next write '
      'succeeds and no power cut during it leaves a temp without its owner',
      () async {
        final bytes = _text('first');
        final counting = VolatileFileSystem(windowsStyle: _windows);
        counting.settle();
        final first = fileSystemBackendWithSeams(
          _base,
          os: counting,
          ownerId: ownerId,
        );
        addTearDown(() => first.dispose());
        await first.write('k', bytes);
        final points = counting.mutations;
        expect(points, greaterThan(0));

        // The first write failed at mutation [n] on a fresh disk, and the instance
        // that failed is returned with its disk, settled.
        Future<(VolatileFileSystem, StorageBackend)> failedFirstWrite(
          int n,
        ) async {
          final disk = VolatileFileSystem(windowsStyle: _windows);
          disk.settle();
          final backend = fileSystemBackendWithSeams(
            _base,
            os: disk,
            ownerId: ownerId,
          );
          disk.throwAt(n, FileSystemException('injected failure', _base));
          await expectLater(
            backend.write('k', bytes),
            throwsA(isA<WriteError>()),
            reason: 'the first write fails at mutation $n',
          );
          disk.settle();
          return (disk, backend);
        }

        for (var n = 1; n <= points; n++) {
          final (_, backend) = await failedFirstWrite(n);
          await backend.write('k2', _text('second'));
          expect(await backend.read('k2'), _text('second'), reason: 'after $n');

          // A power cut during the next write, from the state the failure left.
          for (var kill = 1; ; kill++) {
            final (disk, retrying) = await failedFirstWrite(n);
            disk.failAt(kill);
            var cut = false;
            try {
              await retrying.write('k3', _text('third'));
            } on SimulatedCrash {
              cut = true;
            }
            if (!cut) break;
            for (final state in disk.crashStates()) {
              await _expectTempsOwned(
                state,
                'a power cut at $kill during the write after failure $n',
              );
            }
          }
        }
      },
      timeout: t(60),
    );
  });

  group('a retry that finds the owners folder created by a failed attempt', () {
    const ownerId = 'dddddddddddddddd';

    /// A store with its format mark but no owners folder: the mark was written
    /// before the owners folder existed, so the next instance's attempt creates it.
    Future<VolatileFileSystem> markedWithoutOwners() async {
      final disk = VolatileFileSystem(windowsStyle: _windows);
      disk.settle();
      final warm = fileSystemBackendWithSeams(
        _base,
        os: disk,
        ownerId: 'cccccccccccccccc',
      );
      await warm.write('warm', _text('w'));
      await warm.dispose();
      await disk.deleteFolder(_owners, recursive: true);
      disk.settle();
      return disk;
    }

    test('after a failure at any mutation, the next write leaves no temp '
        'without its owner in any power cut', () async {
      final counting = await markedWithoutOwners();
      final probe = fileSystemBackendWithSeams(
        _base,
        os: counting,
        ownerId: ownerId,
      );
      addTearDown(() => probe.dispose());
      final start = counting.mutations;
      await probe.write('k', _text('first'));
      final points = counting.mutations - start;
      expect(points, greaterThan(0));

      for (var n = 1; n <= points; n++) {
        for (var kill = 1; ; kill++) {
          final disk = await markedWithoutOwners();
          final backend = fileSystemBackendWithSeams(
            _base,
            os: disk,
            ownerId: ownerId,
          );
          disk.throwAt(n, FileSystemException('injected failure', _base));
          await expectLater(
            backend.write('k', _text('first')),
            throwsA(isA<WriteError>()),
            reason: 'the first write fails at mutation $n',
          );
          disk.settle();
          disk.failAt(kill);
          var cut = false;
          try {
            await backend.write('k2', _text('second'));
          } on SimulatedCrash {
            cut = true;
          }
          if (!cut) break;
          for (final state in disk.crashStates()) {
            await _expectTempsOwned(
              state,
              'a power cut at $kill during the retry after failure $n',
            );
          }
        }
      }
    }, timeout: t(60));
  });

  group('a stripe lock file lost in a power cut', () {
    test('the next write through the backend recreates it, and the other '
        'objects keep their bytes and metadata', () async {
      final disk = VolatileFileSystem(windowsStyle: _windows);
      final backend = fileSystemBackendWithSeams(_base, os: disk);
      addTearDown(() => backend.dispose());
      await backend.write(
        'other',
        _text('kept'),
        const WriteOptions(contentType: 'text/plain', metadata: {'a': 'b'}),
      );
      await backend.write('k', _text('old'));
      disk.settle();
      final lockFiles = [
        for (final entry
            in await disk
                .listFolder('$_reserved/locks', recursive: false)
                .toList())
          entry.path,
      ];
      expect(lockFiles, isNotEmpty, reason: 'the writes took stripe locks');
      // A power cut loses every stripe lock file's name.
      for (final path in lockFiles) {
        await disk.deleteFile(path);
      }
      disk.settle();
      final otherBefore = (await backend.head('other'))!;
      final otherBytes = await backend.read('other');

      await backend.write('k', _text('new'));

      final afterLocks = [
        for (final entry
            in await disk
                .listFolder('$_reserved/locks', recursive: false)
                .toList())
          entry.path,
      ];
      expect(afterLocks, isNotEmpty, reason: 'the next write took a lock');
      expect(await backend.read('k'), _text('new'));
      final otherAfter = (await backend.head('other'))!;
      expect(otherAfter.contentType, otherBefore.contentType);
      expect(otherAfter.metadata, otherBefore.metadata);
      expect(await backend.read('other'), otherBytes);
    });
  });

  group('handles and staging of a dead owner go with its owner file', () {
    const other = 'fedcba9876543210';

    test('a dead owner\'s handle folder and staging leftover go, and its owner file goes last', () async {
      final disk = VolatileFileSystem(windowsStyle: _windows);
      await disk.createFolder(_base);
      await disk.createFolder(_reserved);
      await disk.createFolder(_owners);
      await disk.writeFile('$_owners/$_deadOwner', Uint8List(0));
      await disk.createFolder('$_reserved/handles/$_deadOwner');
      await disk.createFolder('$_reserved/handles/$_deadOwner/1');
      await disk.writeFile(
        '$_reserved/handles/$_deadOwner/1/x',
        Uint8List.fromList([1]),
      );
      await disk.createFolder('$_reserved/staging');
      final staged = '$_reserved/staging/$_deadOwner${'0123456789abcdef'}';
      await disk.writeFile(staged, Uint8List.fromList([1]));
      final backend = fileSystemBackendWithSeams(_base, os: disk);
      addTearDown(() => backend.dispose());
      await _open(backend);
      expect(
        await disk.folderExists('$_reserved/handles/$_deadOwner'),
        isFalse,
      );
      expect(await disk.fileExists(staged), isFalse);
      expect(await disk.fileExists('$_owners/$_deadOwner'), isFalse);
    }, timeout: t(30));

    test('a handle folder and a staging leftover of an owner with no owner file stay', () async {
      final disk = VolatileFileSystem(windowsStyle: _windows);
      await disk.createFolder(_base);
      await disk.createFolder(_reserved);
      await disk.createFolder('$_reserved/handles/$other');
      await disk.writeFile(
        '$_reserved/handles/$other/x',
        Uint8List.fromList([1]),
      );
      await disk.createFolder('$_reserved/staging');
      final staged = '$_reserved/staging/$other${'0123456789abcdef'}';
      await disk.writeFile(staged, Uint8List.fromList([1]));
      final backend = fileSystemBackendWithSeams(_base, os: disk);
      addTearDown(() => backend.dispose());
      await _open(backend);
      expect(await disk.folderExists('$_reserved/handles/$other'), isTrue);
      expect(await disk.fileExists(staged), isTrue);
    }, timeout: t(30));
  });

  group(
    'the open sweep removes a write temp only when its owner is provably gone',
    () {
      test('a temp with no owner file survives an open', () async {
        final disk = VolatileFileSystem(windowsStyle: _windows);
        await disk.createFolder(_base);
        const name = 'x.cellar_write.0123456789abcdef0123456789abcdef';
        await disk.writeFile('$_base/$name', Uint8List.fromList([1]));
        final backend = fileSystemBackendWithSeams(_base, os: disk);
        addTearDown(() => backend.dispose());
        await _open(backend);
        expect(await disk.fileExists('$_base/$name'), isTrue);
      }, timeout: t(30));

      test('a temp whose owner file exists and is unlocked is removed, and so is the owner file', () async {
        final disk = VolatileFileSystem(windowsStyle: _windows);
        await disk.createFolder(_base);
        await disk.createFolder(_reserved);
        await disk.createFolder(_owners);
        await disk.writeFile('$_owners/$_deadOwner', Uint8List(0));
        const name = 'x.cellar_write.${_deadOwner}0123456789abcdef';
        await disk.writeFile('$_base/$name', Uint8List.fromList([1]));
        final backend = fileSystemBackendWithSeams(_base, os: disk);
        addTearDown(() => backend.dispose());
        await _open(backend);
        expect(await disk.fileExists('$_base/$name'), isFalse);
        expect(await disk.fileExists('$_owners/$_deadOwner'), isFalse);
      }, timeout: t(30));

      test('a dead owner with three temps loses all three', () async {
        final disk = VolatileFileSystem(windowsStyle: _windows);
        await disk.createFolder(_base);
        await disk.createFolder(_reserved);
        await disk.createFolder(_owners);
        await disk.writeFile('$_owners/$_deadOwner', Uint8List(0));
        final names = [
          for (final key in ['a', 'b', 'c'])
            '$key.cellar_write.${_deadOwner}0123456789abcdef',
        ];
        for (final name in names) {
          await disk.writeFile('$_base/$name', Uint8List.fromList([1]));
        }
        final backend = fileSystemBackendWithSeams(_base, os: disk);
        addTearDown(() => backend.dispose());
        await _open(backend);
        for (final name in names) {
          expect(await disk.fileExists('$_base/$name'), isFalse, reason: name);
        }
        expect(await disk.fileExists('$_owners/$_deadOwner'), isFalse);
      }, timeout: t(30));

      test('the first open takes its owner file before it writes its format mark temp', () async {
        const ownerId = 'aaaaaaaaaaaaaaaa';
        final disk = _RecordingDisk('$_owners/$ownerId');
        final backend = fileSystemBackendWithSeams(
          _base,
          os: disk,
          ownerId: ownerId,
        );
        addTearDown(() => backend.dispose());
        await backend.write('k', Uint8List.fromList([1]));
        expect(disk.ownerFirst, isNotEmpty);
        expect(disk.ownerFirst.every((owned) => owned), isTrue);
      }, timeout: t(30));

      test('a crash-free first open leaves no mark temp behind', () async {
        final disk = VolatileFileSystem(windowsStyle: _windows);
        final backend = fileSystemBackendWithSeams(_base, os: disk);
        addTearDown(() => backend.dispose());
        await backend.write('k', Uint8List.fromList([1]));
        final left = [
          for (final entity
              in await disk.listFolder(_reserved, recursive: false).toList())
            if (formatMarkTempName.hasMatch(entity.path.split('/').last))
              entity.path,
        ];
        expect(left, isEmpty);
      }, timeout: t(30));
    },
  );
}
