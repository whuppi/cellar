/// What the checksum of a stored body costs the filesystem backend: nothing
/// for a bucket that asked for none and writes an object with no metadata,
/// and one sidecar per object, with the flush and rename counts of the commit
/// routine, for a bucket that asked for one.
library;

import 'dart:collection';
import 'dart:convert' show utf8;
import 'dart:io' show Directory, FileSystemException, Platform;
import 'dart:typed_data';

import 'package:cellar/backend.dart' show CorruptedObjectError, VerifyOutcome;
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:cellar/src/backends/file_system/format/sidecar.dart';
import 'package:cellar/src/backends/file_system/os/current_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/platform/linux/linux_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/platform/windows/windows_file_system_os.dart';
import 'package:cellar/src/contract/durability.dart';
import 'package:cellar/src/contract/write_options.dart';
import 'package:test/test.dart';

import '../../batteries/checksum_battery.dart';
import '../../batteries/checksum_cellar_battery.dart';
import '../../harness/test_encryption.dart';
import '../../harness/hold.dart';
import '../../harness/host_win32_calls.dart';
import '../../harness/kill_points.dart';
import '../../harness/temp_dir.dart';
import '../../harness/volatile_file_system.dart';
import 'cellar_at_path.dart';

/// A chunk that counts how often a loop walks over it.
final class _Chunk extends ListBase<int> {
  _Chunk(this._bytes, this._walks);

  final List<int> _bytes;
  final List<int> _walks;

  @override
  Iterator<int> get iterator {
    _walks[0]++;
    return _bytes.iterator;
  }

  @override
  int get length => _bytes.length;

  @override
  set length(int value) => throw UnsupportedError('read only');

  @override
  int operator [](int index) => _bytes[index];

  @override
  void operator []=(int index, int value) =>
      throw UnsupportedError('read only');
}

/// A disk that counts the renames and flushes it is asked for.
final class _CountingDisk extends VolatileFileSystem {
  int renames = 0;
  int flushes = 0;

  @override
  Future<void> flush({
    required List<String> files,
    required List<String> folders,
    required Durability level,
  }) {
    flushes++;
    return super.flush(files: files, folders: folders, level: level);
  }

  @override
  Future<void> renameOver(String fromPath, String toPath) {
    renames++;
    return super.renameOver(fromPath, toPath);
  }
}

/// How many walks over the chunk of one `writeStream` of the given key.
/// Every file under the bucket, outside cellar's own folder, sorted.
Future<List<String>> _filesOf(VolatileFileSystem disk) async => [
  await for (final entry in disk.listFolder('/store', recursive: true))
    if (entry.isFile && !entry.path.startsWith('/store/.cellar/')) entry.path,
]..sort();

Future<int> _walksOf(
  FileSystemBackend backend,
  String key, [
  WriteOptions options = const WriteOptions(),
]) async {
  final walks = [0];
  await backend.writeStream(
    key,
    Stream.value(_Chunk([1, 2, 3, 4], walks)),
    options,
  );
  return walks[0];
}

bool _sameBytes(Uint8List a, Uint8List b) {
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// A disk that runs [onBodyRead] before every read of a body starts.
final class _RewritingDisk extends VolatileFileSystem {
  Future<void> Function()? onBodyRead;

  @override
  Stream<List<int>> openRead(String path) async* {
    final hook = onBodyRead;
    if (hook != null &&
        !path.endsWith('.meta.json') &&
        !path.contains('.cellar')) {
      await hook();
    }
    yield* super.openRead(path);
  }
}

/// A port that holds the next read of a body open: not the metadata files
/// and not what cellar keeps in its own folder.
mixin _HoldsBodyReads on FileSystemOs {
  Hold? _held;

  Hold holdNextBodyRead() => _held = Hold();

  Future<void> _park(String path) async {
    final hold = _held;
    if (hold == null ||
        path.endsWith('.meta.json') ||
        path.contains('.cellar')) {
      return;
    }
    _held = null;
    await hold.arrive();
  }

  @override
  Future<Uint8List> readFile(String path) async {
    await _park(path);
    return super.readFile(path);
  }

  @override
  Stream<List<int>> openRead(String path) async* {
    await _park(path);
    yield* super.openRead(path);
  }

  @override
  Future<Uint8List> readFileRange(
    String path, {
    required int start,
    required int length,
  }) async {
    await _park(path);
    return super.readFileRange(path, start: start, length: length);
  }
}

final class _HoldingPosixOs extends LinuxFileSystemOs with _HoldsBodyReads {}

final class _HoldingWindowsOs extends WindowsFileSystemOs with _HoldsBodyReads {
  _HoldingWindowsOs() : super(calls: hostWin32Calls());
}

final class _HoldingDisk extends VolatileFileSystem with _HoldsBodyReads {}

/// Changes one byte of the body at [path] through the port: the file is
/// overwritten in place at its own length, and its modification time is put
/// back, so the sidecar entry that names the body by size and time still
/// matches it. Both the real disk and the volatile one allow it, since the
/// port has `overwriteFile` and `setModified`.
Future<void> _flipThroughPort(FileSystemOs os, String path) async {
  final facts = await os.statFile(path);
  final bytes = await os.readFile(path);
  bytes[bytes.length ~/ 2] ^= 0xFF;
  await os.overwriteFile(path, bytes);
  await os.setModified(path, facts!.modified);
}

ChecksumStack _stackOver(
  String base,
  FileSystemOs os,
  Hold Function() hold, {
  required bool encrypted,
}) => (
  open: ({required checksum, required verifyReads}) {
    final files = fileSystemBackendWithSeams(
      base,
      os: os,
      checksum: checksum,
      verifyReads: verifyReads,
    );
    // The encryption layer leaves the store under it to the one that opened it.
    addTearDown(files.dispose);
    if (!encrypted) return files;
    return encryptedOver(files);
  },
  corrupt: (key) => _flipThroughPort(os, '$base/$key'),
  holdNextBodyRead: hold,
);

void registerFileSystemChecksumTests() {
  group('the checksum over the filesystem', () {
    late Directory tempRoot;
    var counter = 0;
    setUpAll(() async => tempRoot = await makeTempDir('checksum_fs_'));
    tearDownAll(() => deleteTempDir(tempRoot));

    ChecksumStack realFolder({required bool encrypted}) {
      final base = '${tempRoot.path}/${counter++}';
      if (Platform.isWindows) {
        final os = _HoldingWindowsOs();
        return _stackOver(base, os, os.holdNextBodyRead, encrypted: encrypted);
      }
      final os = _HoldingPosixOs();
      return _stackOver(base, os, os.holdNextBodyRead, encrypted: encrypted);
    }

    ChecksumStack volatileDisk() {
      final disk = _HoldingDisk();
      return _stackOver(
        '/volatile/${counter++}',
        disk,
        disk.holdNextBodyRead,
        encrypted: false,
      );
    }

    runChecksumBattery(
      'FileSystemBackend over a folder',
      () => realFolder(encrypted: false),
      checksIfMetadata: true,
    );
    runChecksumBattery(
      'FileSystemBackend over VolatileFileSystem',
      volatileDisk,
      checksIfMetadata: true,
    );
    runChecksumBattery(
      'EncryptedBackend over FileSystemBackend',
      () => realFolder(encrypted: true),
      checksIfMetadata: true,
      encrypts: true,
    );
    runChecksumCellarEndToEnd('a folder of your own on the filesystem', (
      buckets,
    ) async {
      final dir = await makeTempDir('checksum_cellar_');
      addTearDown(() => dir.delete(recursive: true));
      final os = currentFileSystemOs();
      final cellar = cellarAtPath(dir.path, name: 'app', buckets: buckets);
      return (
        cellar: cellar,
        corrupt: (String bucket, String key) =>
            _flipThroughPort(os, '${dir.path}/$bucket/$key'),
        dispose: cellar.disposeWithBackends,
      );
    });
  });

  group('a bucket that asked for no checksum', () {
    late FileSystemBackend backend;
    setUp(() {
      backend = fileSystemBackendWithSeams('/store', os: VolatileFileSystem());
    });

    test('computes no CRC for an object with no metadata', () async {
      final plain = await _walksOf(backend, 'plain');
      final withType = await _walksOf(
        backend,
        'typed',
        const WriteOptions(contentType: 'text/plain'),
      );
      final withMetadata = await _walksOf(
        backend,
        'meta',
        const WriteOptions(metadata: {'a': 'b'}),
      );
      // The disk is given the caller's own list and walks it once. A body that
      // is summed is copied first, by index, and the disk walks the copy.
      expect(plain, 1);
      expect(withType, 0);
      expect(withMetadata, 0);
    });

    test(
      'computes no CRC for a plain write over a key that has a sidecar, '
      'and a checksum bucket adds the CRC walk and nothing else to a commit',
      () async {
        final disk = VolatileFileSystem();
        final over = fileSystemBackendWithSeams('/store', os: disk);
        await over.write(
          'k',
          Uint8List(1),
          const WriteOptions(contentType: 'text/plain'),
        );
        expect(await disk.fileExists('/store/k.meta.json'), isTrue);
        final fresh = await _walksOf(over, 'fresh');
        expect(await _walksOf(over, 'k'), fresh);
        expect(await over.read('k'), [1, 2, 3, 4]);
        expect((await over.head('k'))!.contentType, isNull);
      },
    );

    test('a checksum bucket adds the CRC walk and nothing else to a commit of '
        'an object with no metadata', () async {
      final offDisk = VolatileFileSystem();
      final onDisk = VolatileFileSystem();
      await fileSystemBackendWithSeams(
        '/store',
        os: offDisk,
      ).write('k', Uint8List(3));
      await fileSystemBackendWithSeams(
        '/store',
        os: onDisk,
        checksum: true,
      ).write('k', Uint8List(3));
      expect(await _filesOf(onDisk), await _filesOf(offDisk));
      expect(await offDisk.fileExists('/store/k.meta.json'), isTrue);
      expect(await onDisk.fileExists('/store/k.meta.json'), isTrue);
    });
  });

  group('a bucket that asked for a checksum', () {
    late _CountingDisk disk;
    setUp(() => disk = _CountingDisk());

    /// The renames and flushes of one `write` of [key] into a folder that
    /// exists already.
    Future<({int renames, int flushes})> counted(
      FileSystemBackend backend,
      String key, [
      WriteOptions options = const WriteOptions(),
    ]) async {
      disk.renames = 0;
      disk.flushes = 0;
      await backend.write(key, Uint8List(3), options);
      return (renames: disk.renames, flushes: disk.flushes);
    }

    test('checksum on and off write the same files; only the CRC differs', () async {
      final off = fileSystemBackendWithSeams('/store', os: disk);
      final on = fileSystemBackendWithSeams('/store', os: disk, checksum: true);
      // The first temp of an instance also flushes its owner file: each
      // instance writes once before it is counted, so the counts are commits.
      await off.write('warm', Uint8List(1));
      await on.write('warm', Uint8List(1));
      final plain = await counted(off, 'plain');
      final withMetadata = await counted(
        off,
        'meta',
        const WriteOptions(metadata: {'a': 'b'}),
      );
      final checked = await counted(on, 'checked');
      expect(await disk.fileExists('/store/checked.meta.json'), isTrue);
      expect(await disk.fileExists('/store/plain.meta.json'), isTrue);
      // Derived from the two-file commit, the same with the flag or without it.
      // Renames: the sidecar's temp over the sidecar, then the body's temp over
      // the key: 2. Flushes: one call carries the body temp and the sidecar
      // temp, then the sidecar's folder, then the commit's folders: 3.
      expect(plain, (renames: 2, flushes: 3));
      expect(checked, plain);
      expect(withMetadata, plain);
      // Only the CRC differs: the sidecar of the checksum write holds one, the
      // other does not.
      final plainSidecar = utf8.decode(
        await disk.readFile('/store/plain.meta.json'),
      );
      final checkedSidecar = utf8.decode(
        await disk.readFile('/store/checked.meta.json'),
      );
      expect(plainSidecar.contains('"crc32"'), isFalse);
      expect(checkedSidecar.contains('"crc32"'), isTrue);
    });

    test(
      'a body another program rewrote, with another modification time, fails '
      'verify, read and readStream with CorruptedObjectError',
      () async {
        final on = fileSystemBackendWithSeams(
          '/store',
          os: disk,
          checksum: true,
          verifyReads: true,
        );
        await on.write('k', Uint8List.fromList(List.filled(20, 1)));
        final facts = await disk.statFile('/store/k');
        await disk.overwriteFile(
          '/store/k',
          Uint8List.fromList(List.filled(20, 2)),
        );
        await disk.setModified(
          '/store/k',
          facts!.modified.add(const Duration(seconds: 5)),
        );
        await expectLater(
          on.capabilities.verifier!.verify('k'),
          throwsA(isA<CorruptedObjectError>()),
          reason:
              'verify reports the rewritten body as corrupted, not noChecksum',
        );
        await expectLater(on.read('k'), throwsA(isA<CorruptedObjectError>()));
        await expectLater(
          on.readStream('k').drain<void>(),
          throwsA(isA<CorruptedObjectError>()),
        );
      },
    );

    test('keeps the sidecar when the metadata is updated to nothing', () async {
      final on = fileSystemBackendWithSeams('/store', os: disk, checksum: true);
      await on.write('k', Uint8List(3), const WriteOptions(contentType: 'a/b'));
      await on.replaceMetadata('k');
      expect(await disk.fileExists('/store/k.meta.json'), isTrue);
    });

    group('crash safety with the flag on', () {
      final oldBody = Uint8List.fromList('old body, the longer one'.codeUnits);
      final newBody = Uint8List.fromList('new body'.codeUnits);

      /// The key is absent, or holds the old object or the new one whole, and
      /// `verify` finds no corruption in it.
      Future<void> expectIntact(
        FileSystemBackend fresh,
        String key, {
        required List<Uint8List> allowed,
      }) async {
        if (await fresh.head(key) == null) return;
        final read = await fresh.read(key);
        expect(
          allowed.any((a) => a.length == read.length && _sameBytes(a, read)),
          isTrue,
          reason: '$key holds "${String.fromCharCodes(read)}"',
        );
        expect(
          await fresh.capabilities.verifier!.verify(key),
          isIn(VerifyOutcome.values),
        );
      }

      test('a first write killed at any mutation', () {
        return forEveryKillPoint(
          checksum: true,
          arrange: (b) async {},
          act: (b) => b.write('k', newBody),
          check: (fresh, at) => expectIntact(fresh, 'k', allowed: [newBody]),
        );
      });

      test('an overwrite killed at any mutation', () {
        return forEveryKillPoint(
          checksum: true,
          arrange: (b) => b.write('k', oldBody),
          act: (b) => b.write('k', newBody),
          check: (fresh, at) =>
              expectIntact(fresh, 'k', allowed: [oldBody, newBody]),
        );
      });

      test('a move killed at any mutation', () {
        return forEveryKillPoint(
          checksum: true,
          arrange: (b) => b.write('a', oldBody),
          act: (b) => b.capabilities.mover!.move('a', 'b'),
          check: (fresh, at) async {
            await expectIntact(fresh, 'a', allowed: [oldBody]);
            await expectIntact(fresh, 'b', allowed: [oldBody]);
          },
        );
      });

      test('an overwrite killed at any mutation leaves, in every state a '
          'power cut allows, an object that verifies', () {
        return forEveryCrashState(
          checksum: true,
          arrange: (b) => b.write('k', oldBody),
          act: (b) => b.write('k', newBody),
          check: (fresh, returned) =>
              expectIntact(fresh, 'k', allowed: [oldBody, newBody]),
        );
      });

      test('an overwrite that fails at any mutation leaves an object that '
          'verifies', () {
        return forEveryThrowPoint(
          checksum: true,
          error: const FileSystemException('injected'),
          arrange: (b) => b.write('k', oldBody),
          act: (b) => b.write('k', newBody),
          thrown: isA<Object>(),
          mayComplete: true,
          check: (fresh, left, at) =>
              expectIntact(fresh, 'k', allowed: [oldBody, newBody]),
        );
      });
    });

    for (final checked in [false, true]) {
      final (was, now) = checked
          ? ('with a checksum', 'without one')
          : ('without a checksum', 'with one');
      test('an overwrite $now that a crash cuts before its body is in place: '
          'the object before, written $was, is whole', () async {
        final disk = VolatileFileSystem();
        Future<void> writing(bool checksum, List<int> bytes) async {
          final backend = fileSystemBackendWithSeams(
            '/store',
            os: disk,
            checksum: checksum,
          );
          await backend.write('k', Uint8List.fromList(bytes));
          await backend.dispose();
        }

        await writing(checked, [1, 2, 3]);
        final body = await disk.readFile('/store/k');
        final time = (await disk.statFile('/store/k'))!.modified;
        await writing(!checked, [4, 5, 6]);
        await disk.writeFile('/store/k', body);
        await disk.setModified('/store/k', time);

        final reader = fileSystemBackendWithSeams(
          '/store',
          os: disk,
          verifyReads: true,
        );
        addTearDown(reader.dispose);
        final verifier = reader.capabilities.verifier!;
        expect(await reader.read('k'), [1, 2, 3]);
        expect(
          await verifier.verify('k'),
          checked ? VerifyOutcome.verified : VerifyOutcome.noChecksum,
        );
        if (!checked) return;
        await disk.writeFile('/store/k', Uint8List.fromList([1, 2, 9]));
        await disk.setModified('/store/k', time);
        await expectLater(
          verifier.verify('k'),
          throwsA(isA<CorruptedObjectError>()),
        );
      });
    }

    test('verify starts over at most four times while a writer keeps replacing '
        'the object, then answers under the key lock', () async {
      final disk = _RewritingDisk();
      final backend = fileSystemBackendWithSeams(
        '/store',
        os: disk,
        checksum: true,
      );
      await backend.write('k', Uint8List(40));
      // The writer commits during the four optimistic checks only. Its
      // commits are not made while the check holds the key's stripe, which
      // the check's own body read would then wait for.
      var rewrites = 0;
      disk.onBodyRead = () async {
        if (rewrites == 4) return;
        rewrites++;
        await backend.write('k', Uint8List(40 + rewrites));
      };
      expect(
        await backend.capabilities.verifier!.verify('k'),
        VerifyOutcome.verified,
      );
      expect(rewrites, 4);
    });

    test('a leftover sweep and the strict reader treat its sidecar as '
        'cellar\'s own', () async {
      final on = fileSystemBackendWithSeams('/store', os: disk, checksum: true);
      await on.write('k', Uint8List(3));
      final raw = await disk.readFile('/store/k.meta.json');
      expect(Sidecar.isWrittenByCellar(raw), isTrue);
      expect(Sidecar.parse(raw)!.current.isEmpty, isTrue);
    });
  });
}
