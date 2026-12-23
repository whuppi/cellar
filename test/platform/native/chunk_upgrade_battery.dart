// vm-only: copies the folder-tree fixtures with dart:io.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart';
import 'package:cellar/src/backends/file_system/file_system_backend_native.dart'
    show fileSystemBackendWithSeams;
import 'package:cellar/src/core/crc32.dart';
import 'package:cellar/src/event_loop/event_loop.dart';
import 'package:cellar/src/decorators/chunked_upgrade/chunked_backend_upgrade.dart'
    show chunkedBackendUpgradeDrained, chunkedUpgradeRungLog;
import 'package:test/test.dart';

import '../../fixtures/stores/chunked/format_1/at_1.0.0/fixture.dart';
import '../../harness/fake_encryptor.dart';
import '../../harness/fixture_law.dart';
import '../../harness/in_memory_backend.dart';
import '../../harness/step_log.dart';
import '../../harness/temp_dir.dart';
import '../../harness/timeouts.dart';
import '../../harness/volatile_file_system.dart';
import '../../batteries/chunk_drain_race_battery.dart'
    show GatedStore, PausedStream;

const String _fsFixture = 'test/fixtures/stores/chunked/format_1/at_1.0.0/fs';
// Written by tag v1.0.0's `EncryptedBackend` over `ChunkedBackend` with the
// scratch `FixtureEncryptor`; the scripts' key lines are in
// `test/fixtures/stores/chunked/format_1/at_1.0.0/fixture.dart`.
const String _encryptedFixture =
    'test/fixtures/stores/chunked/format_1/at_1.0.0/encrypted-fs';
const String _encryptedStreamedFixture =
    'test/fixtures/stores/chunked/format_1/at_1.0.0/encrypted-fs-streamed';

Future<void> _copyTree(Directory from, Directory to) async {
  await to.create(recursive: true);
  await for (final entity in from.list(recursive: false)) {
    final name = entity.uri.pathSegments.where((s) => s.isNotEmpty).last;
    if (entity is Directory) {
      await _copyTree(entity, Directory('${to.path}/$name'));
    } else if (entity is File) {
      await entity.copy('${to.path}/$name');
    }
  }
}

Future<List<String>> _fileNames(Directory root) async {
  final names = <String>[];
  await for (final entity in root.list(recursive: true)) {
    if (entity is File) names.add(entity.path);
  }
  return names;
}

Future<void> _loadIntoVolatile(VolatileFileSystem disk, String source) async {
  Future<void> visit(Directory dir, String path) async {
    await disk.createFolder(path);
    await for (final entity in dir.list()) {
      final name = entity.uri.pathSegments.where((s) => s.isNotEmpty).last;
      if (entity is Directory) {
        await visit(entity, '$path/$name');
      } else if (entity is File) {
        await disk.writeFile('$path/$name', await entity.readAsBytes());
      }
    }
  }

  await visit(Directory(source), '/store');
}

EncryptedBackend _encryptedOver(StorageBackend inner) => EncryptedBackend(
  inner: inner,
  encryptor: FakeEncryptor(streamChunkSize: 64),
  keyResolver: const FixedKeyResolver(chunkedEncryptedKey),
);

Future<void> _expectEncryptedLine(StorageBackend backend) async {
  final listed = [await for (final e in backend.walk('')) e.key]..sort();
  expect(
    listed,
    [for (final o in chunkedEncryptedObjects) o.key]..sort(),
    reason: 'the set of keys',
  );
  for (final obj in chunkedEncryptedObjects) {
    final info = (await backend.head(obj.key))!;
    expect(info.size, obj.size, reason: '${obj.key} size');
    expect(info.contentType, obj.contentType, reason: '${obj.key} type');
    expect(info.metadata, obj.metadata, reason: '${obj.key} metadata');
    await expectObjectLine(backend, obj);
  }
}

/// A backend that blocks its first write until [gate] completes, so a test
/// can read every old object before the drain writes any.
final class _BlockWrites extends ForwardingBackend {
  _BlockWrites(super.inner);

  Future<void>? gate;
  bool blocked = false;
  void Function()? onBlocked;

  @override
  BackendCapabilities get capabilities => inner.capabilities;

  @override
  Future<void> write(
    String key,
    Uint8List bytes, [
    WriteOptions options = const WriteOptions(),
  ]) async {
    if (gate != null && !blocked) {
      blocked = true;
      onBlocked?.call();
      await gate;
    }
    return inner.write(key, bytes, options);
  }
}

/// A current backend that holds the drain's first write and counts calls
/// arriving after it is closed.
final class _DrainProbe extends ForwardingBackend {
  _DrainProbe(super.inner);

  final Completer<void> blocked = Completer<void>();
  final Completer<void> release = Completer<void>();
  bool holding = true;
  bool closed = false;
  final List<String> callsAfterClose = [];

  void _note(String call) {
    if (closed) callsAfterClose.add(call);
  }

  @override
  BackendCapabilities get capabilities => inner.capabilities;

  @override
  Future<void> write(
    String key,
    Uint8List bytes, [
    WriteOptions options = const WriteOptions(),
  ]) async {
    _note('write $key');
    if (holding) {
      holding = false;
      blocked.complete();
      await release.future;
    }
    return inner.write(key, bytes, options);
  }

  @override
  Future<Uint8List> read(String key) async {
    _note('read $key');
    return inner.read(key);
  }

  @override
  Future<ObjectInfo?> head(String key) async {
    _note('head $key');
    return inner.head(key);
  }
}

/// A backend whose writes fail as on a full store, while reads, listings and
/// deletes work.
final class _RefuseWrites extends ForwardingBackend {
  _RefuseWrites(super.inner);

  @override
  BackendCapabilities get capabilities => inner.capabilities;

  @override
  Future<void> write(
    String key,
    Uint8List bytes, [
    WriteOptions options = const WriteOptions(),
  ]) async {
    throw StorageFullError(key, cause: 'a full store');
  }

  @override
  Future<void> writeStream(
    String key,
    Stream<List<int>> byteStream, [
    WriteOptions options = const WriteOptions(),
  ]) async {
    throw StorageFullError(key, cause: 'a full store');
  }
}

/// A backend whose writes store a changed byte while reporting success.
final class _CorruptingWrites extends ForwardingBackend {
  _CorruptingWrites(super.inner);

  @override
  BackendCapabilities get capabilities => inner.capabilities;

  static Uint8List _flipOne(Uint8List bytes) {
    final copy = Uint8List.fromList(bytes);
    if (copy.isNotEmpty) copy[copy.length ~/ 2] ^= 0xFF;
    return copy;
  }

  @override
  Future<void> write(
    String key,
    Uint8List bytes, [
    WriteOptions options = const WriteOptions(),
  ]) {
    return inner.write(key, _flipOne(bytes), options);
  }

  @override
  Future<void> writeStream(
    String key,
    Stream<List<int>> byteStream, [
    WriteOptions options = const WriteOptions(),
  ]) async {
    final bytes = <int>[];
    await for (final piece in byteStream) {
      bytes.addAll(piece);
    }
    await inner.write(key, _flipOne(Uint8List.fromList(bytes)), options);
  }
}

const _bound = Duration(seconds: 20);

/// A volatile disk holding the old object `k`, two chunks of [1, 2, 3, 4], in
/// `/store`, and the empty folder `/cur` for the current store.
Future<VolatileFileSystem> _oldDisk() async {
  final disk = VolatileFileSystem();
  await disk.createFolder('/store');
  await disk.createFolder('/cur');
  await disk.writeFile('/store/k__g0__c0', Uint8List.fromList([1, 2]));
  await disk.writeFile('/store/k__g0__c1', Uint8List.fromList([3, 4]));
  await disk.writeFile('/store/k__manifest', Uint8List(0));
  await disk.writeFile(
    '/store/k__manifest.meta.json',
    utf8.encode(
      jsonEncode({
        'contentType': 'application/octet-stream',
        'metadata': {'generation': '0', 'chunkCount': '2', 'totalSize': '4'},
      }),
    ),
  );
  return disk;
}

/// The chunk upgrade's walls: a 1.0.0 fixture of the chunk stack over the
/// file system and over the file system under encryption opens and reads the
/// line (G3), the rung is logged (G4), a fault at every write leaves every
/// object whole (G5), and a fresh store runs no rung (G7).
/// A 1.0.0 chunked disk in which `a` and `a/b` are both objects: the fixture's
/// `fs/` with the records of `a-1` copied under the key `a`. A 1.0.0 store can
/// hold that pair, since its chunk layer keeps each key's records under the key's
/// own name.
Future<Directory> _conflictingDisk(String path) async {
  final dir = Directory(path);
  await _copyTree(Directory(_fsFixture), dir);
  await for (final entity in dir.list()) {
    final name = entity.uri.pathSegments.last;
    if (entity is File && name.startsWith('a-1__')) {
      await entity.copy('${dir.path}/a${name.substring('a-1'.length)}');
    }
  }
  return dir;
}

/// Runs [body] over the conflicting disk, opened the way the migration guide
/// opens it: two instances of one folder.
Future<void> _overConflictingDisk(
  Future<void> Function(ChunkedBackendUpgrade upgrade) body,
) async {
  final folder = await makeTempDir('cellar_conflict_');
  addTearDown(() => folder.delete(recursive: true));
  final dir = await _conflictingDisk('${folder.path}/store');
  final old = FileSystemBackend(dir.path);
  final current = FileSystemBackend(dir.path);
  final upgrade = ChunkedBackendUpgrade(oldStore: old, current: current);
  try {
    await body(upgrade);
  } finally {
    await upgrade.dispose();
    await old.dispose();
    await current.dispose();
  }
}

void runChunkUpgradeTests() {
  tearDown(chunkedUpgradeRungLog.clear);

  group('G3: the chunked 1.0.0 fixture', () {
    test(
      'over the file system: reads before any move and after the drain',
      () async {
        final folder = await makeTempDir('cellar_chunk_upgrade_');
        addTearDown(() => folder.delete(recursive: true));
        final oldDir = Directory('${folder.path}/old');
        await _copyTree(Directory(_fsFixture), oldDir);
        final curDir = Directory('${folder.path}/cur');
        await curDir.create();
        final old = FileSystemBackend(oldDir.path);
        final blocked = Completer<void>();
        final release = Completer<void>();
        final currentBackend = FileSystemBackend(curDir.path);
        final current = _BlockWrites(currentBackend)
          ..gate = release.future
          ..onBlocked = () {
            if (!blocked.isCompleted) blocked.complete();
          };
        final upgrade = ChunkedBackendUpgrade(oldStore: old, current: current);
        try {
          await blocked.future.boundedStep(
            _bound,
            'the drain reaches its first write',
          );
          await expectStoreLine(upgrade, chunkedFileSystemObjects);
          release.complete();
          await chunkedBackendUpgradeDrained(upgrade)
              .boundedStep(_bound, 'the drain ends');
          await expectStoreLine(upgrade, chunkedFileSystemObjects);
          final oldNames = await _fileNames(oldDir);
          expect(
            oldNames.where(
              (n) => n.contains('__manifest') || n.contains('__g0__c'),
            ),
            isEmpty,
            reason: 'the old records are gone from the old folder',
          );
          final fresh = FileSystemBackend(curDir.path);
          try {
            await expectStoreLine(fresh, chunkedFileSystemObjects);
          } finally {
            await fresh.dispose();
          }
        } finally {
          if (!release.isCompleted) release.complete();
          await upgrade.dispose();
          await old.dispose();
          await current.dispose();
          await currentBackend.dispose();
        }
      },
      timeout: t(30),
    );

    test(
      'over two instances of one folder (the guide\'s own example): the '
      'listing hides the old record names before and after the drain',
      () async {
        final folder = await makeTempDir('cellar_chunk_upgrade_');
        addTearDown(() => folder.delete(recursive: true));
        final storeDir = Directory('${folder.path}/store');
        await _copyTree(Directory(_fsFixture), storeDir);
        final old = FileSystemBackend(storeDir.path);
        final current = FileSystemBackend(storeDir.path);
        final upgrade = ChunkedBackendUpgrade(oldStore: old, current: current);
        try {
          await expectStoreLine(upgrade, chunkedFileSystemObjects);
          await chunkedBackendUpgradeDrained(upgrade)
              .boundedStep(_bound, 'the drain ends');
          await expectStoreLine(upgrade, chunkedFileSystemObjects);
        } finally {
          await upgrade.dispose();
          await old.dispose();
          await current.dispose();
        }
      },
      timeout: t(30),
    );

    test('over the file system in one folder: reads the line after the '
        'drain and leaves no old record file', () async {
      final folder = await makeTempDir('cellar_chunk_upgrade_');
      addTearDown(() => folder.delete(recursive: true));
      final storeDir = Directory('${folder.path}/store');
      await _copyTree(Directory(_fsFixture), storeDir);
      final backend = FileSystemBackend(storeDir.path);
      final upgrade = ChunkedBackendUpgrade(
        oldStore: backend,
        current: backend,
      );
      try {
        chunkedUpgradeRungLog.clear();
        await chunkedBackendUpgradeDrained(upgrade)
            .boundedStep(_bound, 'the drain ends');
        expect(chunkedUpgradeRungLog, ['chunked']);
        await expectStoreLine(upgrade, chunkedFileSystemObjects);
        final fresh = FileSystemBackend(storeDir.path);
        try {
          await expectStoreLine(fresh, chunkedFileSystemObjects);
        } finally {
          await fresh.dispose();
        }
        final names = await _fileNames(storeDir);
        expect(
          names.where((n) => n.contains('__manifest') || n.contains('__g0__c')),
          isEmpty,
        );
      } finally {
        await upgrade.dispose();
        await backend.dispose();
      }
    }, timeout: t(30));

    test('F5: after the drain, new writes land in the current space and no '
        'old-layout name is written again', () async {
      final folder = await makeTempDir('cellar_chunk_f5_');
      addTearDown(() => folder.delete(recursive: true));
      final storeDir = Directory('${folder.path}/store');
      await _copyTree(Directory(_fsFixture), storeDir);
      final backend = FileSystemBackend(storeDir.path);
      final upgrade = ChunkedBackendUpgrade(
        oldStore: backend,
        current: backend,
      );
      try {
        await chunkedBackendUpgradeDrained(upgrade)
            .boundedStep(_bound, 'the drain ends');
        final bytes = Uint8List.fromList(List.generate(200, (i) => i % 251));
        await upgrade.write('new', bytes);
        await upgrade.write(
          'newest',
          Uint8List.fromList(List.generate(64, (i) => i % 7)),
          const WriteOptions(contentType: 'c/t', metadata: {'m': '1'}),
        );
        await upgrade.replaceMetadata(
          'newest',
          contentType: 'c/t2',
          metadata: {'m': '2'},
        );
        await upgrade.copy('new', 'copied');
        await backend.move('copied', 'moved');
        await upgrade.delete('a-2');

        expect(await upgrade.read('new'), bytes);
        final names = await _fileNames(storeDir);
        expect(
          names
              .where(
                (n) =>
                    n.contains('__manifest') ||
                    n.contains('__g') ||
                    n.contains('__c'),
              )
              .toList(),
          isEmpty,
          reason: 'the old chunk layout is never written again',
        );
      } finally {
        await upgrade.dispose();
        await backend.dispose();
      }
    }, timeout: t(30));

    test('F12: caller files in each fixture folder whose names look like old '
        'records survive the drain byte for byte', () async {
      for (final (label, source) in [
        ('fs', _fsFixture),
        ('encrypted-fs', _encryptedFixture),
        ('encrypted-fs-streamed', _encryptedStreamedFixture),
      ]) {
        final folder = await makeTempDir('cellar_chunk_f12_');
        addTearDown(() => folder.delete(recursive: true));
        final storeDir = Directory('${folder.path}/store');
        await _copyTree(Directory(source), storeDir);
        final callerManifest = Uint8List.fromList([10, 20, 30, 40]);
        final callerChunk = Uint8List.fromList([50, 60, 70]);
        final manifestFile = File('${storeDir.path}/caller__manifest')
          ..writeAsBytesSync(callerManifest);
        final chunkFile = File('${storeDir.path}/caller__g0__c0')
          ..writeAsBytesSync(callerChunk);

        final backend = FileSystemBackend(storeDir.path);
        final upgrade = ChunkedBackendUpgrade(
          oldStore: backend,
          current: backend,
        );
        try {
          await chunkedBackendUpgradeDrained(upgrade)
              .boundedStep(_bound, 'the drain ends: $label');
          expect(
            manifestFile.readAsBytesSync(),
            callerManifest,
            reason: '$label caller__manifest bytes',
          );
          expect(
            chunkFile.readAsBytesSync(),
            callerChunk,
            reason: '$label caller__g0__c0 bytes',
          );
          if (label == 'fs') {
            for (final obj in chunkedFileSystemObjects) {
              await expectObjectLine(upgrade, obj);
              await expectObjectLine(backend, obj);
            }
          }
        } finally {
          await upgrade.dispose();
          await backend.dispose();
        }
      }
    }, timeout: t(60));

    test('under encryption: reads before any move, after the drain, and '
        'from a fresh encrypted stack', () async {
      final folder = await makeTempDir('cellar_chunk_encrypted_');
      addTearDown(() => folder.delete(recursive: true));
      final oldDir = Directory('${folder.path}/old');
      await _copyTree(Directory(_encryptedFixture), oldDir);
      final curDir = Directory('${folder.path}/cur');
      await curDir.create();
      final old = FileSystemBackend(oldDir.path);
      final blocked = Completer<void>();
      final release = Completer<void>();
      final currentBackend = FileSystemBackend(curDir.path);
      final current = _BlockWrites(currentBackend)
        ..gate = release.future
        ..onBlocked = () {
          if (!blocked.isCompleted) blocked.complete();
        };
      final upgrade = ChunkedBackendUpgrade(oldStore: old, current: current);
      final encrypted = _encryptedOver(upgrade);
      try {
        await blocked.future.boundedStep(
          _bound,
          'the drain reaches its first write',
        );
        await _expectEncryptedLine(encrypted);
        release.complete();
        await chunkedBackendUpgradeDrained(upgrade)
            .boundedStep(_bound, 'the drain ends');
        await _expectEncryptedLine(encrypted);
        final freshFs = FileSystemBackend(curDir.path);
        final freshEncrypted = _encryptedOver(freshFs);
        try {
          await _expectEncryptedLine(freshEncrypted);
        } finally {
          await freshEncrypted.dispose();
          await freshFs.dispose();
        }
      } finally {
        if (!release.isCompleted) release.complete();
        await upgrade.dispose();
        await old.dispose();
        await current.dispose();
        await currentBackend.dispose();
      }
    }, timeout: t(30));

    test(
      'under encryption in one folder: the line holds after the drain',
      () async {
        final folder = await makeTempDir('cellar_chunk_encrypted_');
        addTearDown(() => folder.delete(recursive: true));
        final storeDir = Directory('${folder.path}/store');
        await _copyTree(Directory(_encryptedFixture), storeDir);
        final backend = FileSystemBackend(storeDir.path);
        final upgrade = ChunkedBackendUpgrade(
          oldStore: backend,
          current: backend,
        );
        final encrypted = _encryptedOver(upgrade);
        try {
          await chunkedBackendUpgradeDrained(upgrade)
              .boundedStep(_bound, 'the drain ends');
          await _expectEncryptedLine(encrypted);
          final freshFs = FileSystemBackend(storeDir.path);
          final freshEncrypted = _encryptedOver(freshFs);
          try {
            await _expectEncryptedLine(freshEncrypted);
          } finally {
            await freshEncrypted.dispose();
            await freshFs.dispose();
          }
        } finally {
          await encrypted.dispose();
          await upgrade.dispose();
          await backend.dispose();
        }
      },
      timeout: t(30),
    );

    test(
      'the streamed encrypted fixture on disk reads back byte for byte',
      () async {
        final folder = await makeTempDir('cellar_chunk_encrypted_streamed_');
        addTearDown(() => folder.delete(recursive: true));
        final storeDir = Directory('${folder.path}/store');
        await _copyTree(Directory(_encryptedStreamedFixture), storeDir);
        final backend = FileSystemBackend(storeDir.path);
        final upgrade = ChunkedBackendUpgrade(
          oldStore: backend,
          current: backend,
        );
        final encrypted = _encryptedOver(upgrade);
        try {
          await chunkedBackendUpgradeDrained(upgrade)
              .boundedStep(_bound, 'the drain ends');
          await expectStoreLine(encrypted, chunkedEncryptedStreamedObjects);
        } finally {
          await encrypted.dispose();
          await upgrade.dispose();
          await backend.dispose();
        }
      },
      timeout: t(30),
    );

    test('deleting one old key leaves a neighbour whose name begins with it '
        'whole', () async {
      final old = InMemoryBackend();
      Future<void> oldObject(String key, List<int> bytes) async {
        await old.write(
          '${key}__manifest',
          Uint8List(0),
          WriteOptions(
            contentType: 'application/octet-stream',
            metadata: {
              'generation': '0',
              'chunkCount': '1',
              'totalSize': '${bytes.length}',
            },
          ),
        );
        await old.write(
          '${key}__g0__c0',
          Uint8List.fromList(bytes),
          WriteOptions(contentType: 'application/octet-stream'),
        );
      }

      await oldObject('a', [1, 2, 3, 4, 5]);
      await oldObject('a__gallery', [9, 8, 7, 6, 5, 4]);
      final full = _RefuseWrites(InMemoryBackend());
      final upgrade = ChunkedBackendUpgrade(oldStore: old, current: full);
      try {
        await chunkedBackendUpgradeDrained(upgrade)
            .boundedStep(_bound, 'the drain with no room ends');
        await upgrade.delete('a');
        expect(await upgrade.exists('a'), isFalse);
        expect(
          await upgrade.read('a__gallery'),
          Uint8List.fromList([9, 8, 7, 6, 5, 4]),
        );
        expect([await for (final e in upgrade.walk('')) e.key], ['a__gallery']);
      } finally {
        await upgrade.dispose();
        await full.dispose();
      }
      final roomy = InMemoryBackend();
      final second = ChunkedBackendUpgrade(oldStore: old, current: roomy);
      try {
        await chunkedBackendUpgradeDrained(second)
            .boundedStep(_bound, 'the drain with room ends');
        expect(
          await second.read('a__gallery'),
          Uint8List.fromList([9, 8, 7, 6, 5, 4]),
        );
        expect([await for (final e in second.walk('')) e.key], ['a__gallery']);
      } finally {
        await second.dispose();
        await roomy.dispose();
        await old.dispose();
      }
    }, timeout: t(20));
  });

  group('an op over a conflicting pair (a and a/b) of the 1.0.0 store', () {
    // Each test checks the refusal and that both objects keep their sizes: 150
    // bytes for `a` and `a/b`, as the fixture holds them.
    Future<void> expectPairKept(ChunkedBackendUpgrade upgrade) async {
      expect((await upgrade.head('a/b'))?.size, 150, reason: 'a/b');
      expect((await upgrade.head('a'))?.size, 150, reason: 'a');
    }

    test('write below an object is refused', () async {
      await _overConflictingDisk((upgrade) async {
        await expectLater(
          upgrade.write('a/b', Uint8List.fromList([1, 2, 3])),
          throwsA(isA<KeyConflictError>()),
        );
        await expectPairKept(upgrade);
      });
    }, timeout: t(30));

    test('writeStream below an object is refused', () async {
      await _overConflictingDisk((upgrade) async {
        await expectLater(
          upgrade.writeStream(
            'a/b',
            Stream.value(Uint8List.fromList([1, 2, 3])),
          ),
          throwsA(isA<KeyConflictError>()),
        );
        await expectPairKept(upgrade);
      });
    }, timeout: t(30));

    test('write above an object is refused', () async {
      await _overConflictingDisk((upgrade) async {
        await expectLater(
          upgrade.write('a', Uint8List.fromList([1, 2, 3])),
          throwsA(isA<KeyConflictError>()),
        );
        await expectPairKept(upgrade);
      });
    }, timeout: t(30));

    test('copy onto a key below an object is refused', () async {
      await _overConflictingDisk((upgrade) async {
        await expectLater(
          upgrade.copy('b', 'a/b'),
          throwsA(isA<KeyConflictError>()),
        );
        await expectPairKept(upgrade);
      });
    }, timeout: t(30));

    test('move onto a key below an object is refused', () async {
      await _overConflictingDisk((upgrade) async {
        final cellar = Cellar.withBackends({
          'default': upgrade,
        }, defaultBucket: 'default');
        await cellar.open();
        try {
          await expectLater(
            cellar.move('b', 'a/b'),
            throwsA(isA<KeyConflictError>()),
          );
          await expectPairKept(upgrade);
        } finally {
          await cellar.dispose();
        }
      });
    }, timeout: t(30));
  });

  group('replaceMetadata of an object the drain cannot move', () {
    test('the drain finishes, and the object stays readable with its new '
        'metadata', () async {
      await _overConflictingDisk((upgrade) async {
        // The drain moves `a/b` into the current store, which then holds a folder
        // `a` that the object `a` cannot be written over.
        await chunkedBackendUpgradeDrained(upgrade)
            .boundedStep(_bound, 'the drain ends');
        await upgrade.replaceMetadata('a', metadata: {'k': 'v2'});
        final info = await upgrade.head('a');
        expect(info?.size, 150, reason: 'a keeps its bytes');
        expect(info?.metadata, {'k': 'v2'}, reason: 'a takes the new metadata');
        expect((await upgrade.read('a')).length, 150, reason: 'a is readable');
        expect((await upgrade.head('a/b'))?.size, 150, reason: 'a/b is kept');
      });
    }, timeout: t(30));
  });

  group('a checksum kept in a 1.0.0 manifest', () {
    final body = Uint8List.fromList([1, 2, 3, 4, 5, 6, 7, 8]);
    final crc = Crc32.text(Crc32.of(body));

    Future<
      ({Directory folder, FileSystemBackend old, FileSystemBackend current})
    >
    rig(String label) async {
      final folder = await makeTempDir('cellar_chunk_crc_$label');
      final oldDir = Directory('${folder.path}/old');
      final curDir = Directory('${folder.path}/cur');
      await oldDir.create();
      await curDir.create();
      return (
        folder: folder,
        old: FileSystemBackend(oldDir.path),
        current: FileSystemBackend(curDir.path, checksum: true),
      );
    }

    test('the drain keeps it and a fresh backend verifies it', () async {
      final r = await rig('ok');
      addTearDown(() => r.folder.delete(recursive: true));
      await r.old.write('checked__g0__c0', body);
      await r.old.write(
        'checked__manifest',
        Uint8List(0),
        WriteOptions(
          metadata: {
            'generation': '0',
            'chunkCount': '1',
            'totalSize': '${body.length}',
            'cellar.crc32': crc,
          },
        ),
      );
      final upgrade = ChunkedBackendUpgrade(
        oldStore: r.old,
        current: r.current,
      );
      try {
        await chunkedBackendUpgradeDrained(upgrade)
            .boundedStep(_bound, 'the drain ends');
        final fresh = FileSystemBackend('${r.folder.path}/cur');
        try {
          expect(await fresh.read('checked'), body);
          expect(
            await fresh.capabilities.verifier!.verify('checked'),
            VerifyOutcome.verified,
          );
        } finally {
          await fresh.dispose();
        }
      } finally {
        await upgrade.dispose();
        await r.old.dispose();
        await r.current.dispose();
      }
    }, timeout: t(30));

    test('changed bytes are refused and the old object stays', () async {
      final r = await rig('bad');
      addTearDown(() => r.folder.delete(recursive: true));
      final changed = Uint8List.fromList(body)..[3] ^= 0xff;
      await r.old.write('checked__g0__c0', changed);
      await r.old.write(
        'checked__manifest',
        Uint8List(0),
        WriteOptions(
          metadata: {
            'generation': '0',
            'chunkCount': '1',
            'totalSize': '${body.length}',
            'cellar.crc32': crc,
          },
        ),
      );
      final upgrade = ChunkedBackendUpgrade(
        oldStore: r.old,
        current: r.current,
      );
      try {
        await chunkedBackendUpgradeDrained(upgrade)
            .boundedStep(_bound, 'the drain ends');
        expect(await r.current.head('checked'), isNull);
        expect(await r.old.head('checked__manifest'), isNotNull);
        await expectLater(
          upgrade.read('checked'),
          throwsA(isA<CorruptedObjectError>()),
        );
      } finally {
        await upgrade.dispose();
        await r.old.dispose();
        await r.current.dispose();
      }
    }, timeout: t(30));

    test('under encryption, the ciphertext checksum is kept and verify '
        'passes', () async {
      final folder = await makeTempDir('cellar_chunk_crc_enc');
      addTearDown(() => folder.delete(recursive: true));
      final oldDir = Directory('${folder.path}/old');
      final curDir = Directory('${folder.path}/cur');
      await curDir.create();
      await _copyTree(Directory(_encryptedFixture), oldDir);
      final metaFile = File('${oldDir.path}/plain__manifest.meta.json');
      final meta = (jsonDecode(await metaFile.readAsString()) as Map)
          .cast<String, Object?>();
      final metadata = (meta['metadata'] as Map).cast<String, Object?>();
      final cipherCrc = Crc32();
      for (var i = 0; i < 4; i++) {
        cipherCrc.add(
          await File('${oldDir.path}/plain__g0__c$i').readAsBytes(),
        );
      }
      metadata['cellar.crc32'] = Crc32.text(cipherCrc.value);
      await metaFile.writeAsString(jsonEncode(meta));
      final old = FileSystemBackend(oldDir.path);
      final current = FileSystemBackend(curDir.path, checksum: true);
      final upgrade = ChunkedBackendUpgrade(oldStore: old, current: current);
      final encrypted = _encryptedOver(upgrade);
      try {
        await chunkedBackendUpgradeDrained(upgrade)
            .boundedStep(_bound, 'the drain ends');
        await _expectEncryptedLine(encrypted);
        final freshFs = FileSystemBackend(curDir.path);
        final freshEncrypted = _encryptedOver(freshFs);
        try {
          await _expectEncryptedLine(freshEncrypted);
          expect(
            await freshEncrypted.capabilities.verifier!.verify('plain'),
            VerifyOutcome.verified,
          );
        } finally {
          await freshEncrypted.dispose();
          await freshFs.dispose();
        }
      } finally {
        await encrypted.dispose();
        await upgrade.dispose();
        await old.dispose();
        await current.dispose();
      }
    }, timeout: t(30));
  });

  group('G4/G7: the chunk rung and a fresh store', () {
    test(
      'a fresh folder runs no rung; a write lands plainly and is listed',
      () async {
        final folder = await makeTempDir('cellar_chunk_fresh_');
        addTearDown(() => folder.delete(recursive: true));
        final backend = FileSystemBackend(folder.path);
        final upgrade = ChunkedBackendUpgrade(
          oldStore: backend,
          current: backend,
        );
        try {
          chunkedUpgradeRungLog.clear();
          await chunkedBackendUpgradeDrained(upgrade)
              .boundedStep(_bound, 'the drain ends');
          expect(chunkedUpgradeRungLog, isEmpty);
          final bytes = Uint8List.fromList(List.generate(200, (i) => i % 256));
          await upgrade.write('k', bytes);
          expect(await upgrade.read('k'), bytes);
          expect(chunkedUpgradeRungLog, isEmpty);
          final fresh = FileSystemBackend(folder.path);
          try {
            expect(await fresh.read('k'), bytes);
            expect([await for (final e in fresh.walk('')) e.key], ['k']);
          } finally {
            await fresh.dispose();
          }
        } finally {
          await upgrade.dispose();
          await backend.dispose();
        }
      },
      timeout: t(20),
    );
  });

  group(
    'G5: a fault at every write of the drain leaves every object whole',
    () {
      test('on a full store: read, list and delete pass, and the drain '
          'finishes when there is room again', () async {
        final folder = await makeTempDir('cellar_chunk_full_');
        addTearDown(() => folder.delete(recursive: true));
        final oldDir = Directory('${folder.path}/old');
        await _copyTree(Directory(_fsFixture), oldDir);
        final curDir = Directory('${folder.path}/cur');
        await curDir.create();
        final old = FileSystemBackend(oldDir.path);
        final full = _RefuseWrites(FileSystemBackend(curDir.path));
        final upgrade = ChunkedBackendUpgrade(oldStore: old, current: full);
        try {
          await chunkedBackendUpgradeDrained(upgrade)
              .boundedStep(_bound, 'the blocked drain ends');
          await expectStoreLine(upgrade, chunkedFileSystemObjects);
          await upgrade.delete('b');
          expect(await upgrade.exists('b'), isFalse);
          expect(
            [await for (final e in upgrade.walk('')) e.key]..sort(),
            [
              for (final o in chunkedFileSystemObjects)
                if (o.key != 'b') o.key,
            ]..sort(),
          );
        } finally {
          await upgrade.dispose();
          await old.dispose();
          await full.dispose();
        }

        final reopenedOld = FileSystemBackend(oldDir.path);
        final roomy = FileSystemBackend(curDir.path);
        final reopened = ChunkedBackendUpgrade(
          oldStore: reopenedOld,
          current: roomy,
        );
        try {
          await chunkedBackendUpgradeDrained(reopened)
              .boundedStep(_bound, 'the drain with room');
          final remaining = [
            for (final o in chunkedFileSystemObjects)
              if (o.key != 'b') o,
          ];
          await expectStoreLine(reopened, remaining);
          final fresh = FileSystemBackend(curDir.path);
          try {
            await expectStoreLine(fresh, remaining);
          } finally {
            await fresh.dispose();
          }
        } finally {
          await reopened.dispose();
          await reopenedOld.dispose();
          await roomy.dispose();
        }
      }, timeout: t(30));

      test('over the volatile file system', () async {
        var disk = VolatileFileSystem();
        await _loadIntoVolatile(disk, _fsFixture);
        var backend = fileSystemBackendWithSeams('/store', os: disk);
        final base = disk.mutations;
        final upgrade = ChunkedBackendUpgrade(
          oldStore: backend,
          current: backend,
        );
        await chunkedBackendUpgradeDrained(upgrade)
            .boundedStep(_bound, 'the clean drain');
        final total = disk.mutations - base;
        await upgrade.dispose();
        await backend.dispose();
        expect(total, greaterThan(0));

        for (var nth = 1; nth <= total; nth++) {
          disk = VolatileFileSystem();
          await _loadIntoVolatile(disk, _fsFixture);
          backend = fileSystemBackendWithSeams('/store', os: disk);
          disk.throwAt(
            nth,
            const FileSystemException('no room', '/store', OSError('full')),
          );
          final first = ChunkedBackendUpgrade(
            oldStore: backend,
            current: backend,
          );
          await chunkedBackendUpgradeDrained(first)
              .boundedStep(_bound, 'the draining run stops');
          await first.dispose();
          await backend.dispose();

          final reopenedBackend = fileSystemBackendWithSeams(
            '/store',
            os: disk,
          );
          final reopened = ChunkedBackendUpgrade(
            oldStore: reopenedBackend,
            current: reopenedBackend,
          );
          try {
            await chunkedBackendUpgradeDrained(reopened)
                .boundedStep(_bound, 'the reopened drain');
            await expectStoreLine(reopened, chunkedFileSystemObjects);
            // A write of each key is K's next write, which reclaims the old
            // chunk records its manifest does not name.
            for (final obj in chunkedFileSystemObjects) {
              await reopened.write(
                obj.key,
                await reopened.read(obj.key),
                WriteOptions(
                  contentType: obj.contentType,
                  metadata: obj.metadata,
                ),
              );
            }
            final fresh = fileSystemBackendWithSeams('/store', os: disk);
            try {
              await expectStoreLine(fresh, chunkedFileSystemObjects);
            } finally {
              await fresh.dispose();
            }
          } finally {
            await reopened.dispose();
            await reopenedBackend.dispose();
          }
        }
      }, timeout: t(60));

      test(
        'a fault at every write of deleting an old key never leaves it corrupt',
        () async {
          const body = [1, 2, 3, 4, 5];
          Future<void> loadOld(VolatileFileSystem disk) async {
            await disk.createFolder('/store');
            await disk.writeFile('/store/k__manifest', Uint8List(0));
            await disk.writeFile(
              '/store/k__manifest.meta.json',
              utf8.encode(
                jsonEncode({
                  'contentType': 'application/octet-stream',
                  'metadata': {
                    'generation': '0',
                    'chunkCount': '1',
                    'totalSize': '${body.length}',
                  },
                }),
              ),
            );
            await disk.writeFile('/store/k__g0__c0', Uint8List.fromList(body));
          }

          var disk = VolatileFileSystem();
          await loadOld(disk);
          var old = fileSystemBackendWithSeams('/store', os: disk);
          var current = _RefuseWrites(InMemoryBackend());
          var upgrade = ChunkedBackendUpgrade(oldStore: old, current: current);
          await chunkedBackendUpgradeDrained(upgrade)
              .boundedStep(_bound, 'the blocked drain ends');
          final base = disk.mutations;
          await upgrade.delete('k');
          final total = disk.mutations - base;
          await upgrade.dispose();
          await old.dispose();
          await current.dispose();
          expect(total, greaterThan(0));

          for (var nth = 1; nth <= total; nth++) {
            disk = VolatileFileSystem();
            await loadOld(disk);
            old = fileSystemBackendWithSeams('/store', os: disk);
            current = _RefuseWrites(InMemoryBackend());
            upgrade = ChunkedBackendUpgrade(oldStore: old, current: current);
            await chunkedBackendUpgradeDrained(upgrade)
                .boundedStep(_bound, 'the blocked drain ends');
            disk.throwAt(
              nth,
              const FileSystemException('no room', '/store', OSError('full')),
            );
            try {
              await upgrade.delete('k');
            } on StorageError {
              // The injected fault ends the call where it fired.
            }
            await upgrade.dispose();
            await old.dispose();
            await current.dispose();

            final reopenedOld = fileSystemBackendWithSeams('/store', os: disk);
            final blocked = _RefuseWrites(InMemoryBackend());
            final reopened = ChunkedBackendUpgrade(
              oldStore: reopenedOld,
              current: blocked,
            );
            try {
              await chunkedBackendUpgradeDrained(reopened)
                  .boundedStep(_bound, 'the reopened drain stops');
              if (await reopened.exists('k')) {
                expect(
                  await reopened.read('k'),
                  Uint8List.fromList(body),
                  reason: 'nth $nth left a partial old object',
                );
              } else {
                await expectLater(
                  reopened.read('k'),
                  throwsA(isA<ObjectNotFoundError>()),
                );
              }
              // K's next delete reclaims the chunks a crash left unnamed.
              await reopened.delete('k');
              final leftovers = <String>[];
              await for (final entry in disk.listFolder(
                '/store',
                recursive: true,
              )) {
                if (entry.isFile && entry.path.contains('/k__')) {
                  leftovers.add(entry.path);
                }
              }
              expect(
                leftovers,
                isEmpty,
                reason: 'nth $nth left ${leftovers.join(', ')}',
              );
            } finally {
              await reopened.dispose();
              await reopenedOld.dispose();
              await blocked.dispose();
            }
          }
        },
        timeout: t(60),
      );

      test('a copy that does not match the bytes read is refused, and the '
          'old records stay', () async {
        final folder = await makeTempDir('cellar_chunk_corrupt_');
        addTearDown(() => folder.delete(recursive: true));
        final oldDir = Directory('${folder.path}/old');
        await _copyTree(Directory(_fsFixture), oldDir);
        final badDir = Directory('${folder.path}/bad');
        await badDir.create();
        final old = FileSystemBackend(oldDir.path);
        final badBackend = FileSystemBackend(badDir.path);
        final bad = _CorruptingWrites(badBackend);
        final upgrade = ChunkedBackendUpgrade(oldStore: old, current: bad);
        try {
          await chunkedBackendUpgradeDrained(upgrade)
              .boundedStep(_bound, 'the drain stops at the bad copy');
          final names = await _fileNames(oldDir);
          expect(
            names.where((n) => n.contains('__manifest')),
            isNotEmpty,
            reason: 'the old manifest records stay after the bad copy',
          );
        } finally {
          await upgrade.dispose();
          await old.dispose();
          await bad.dispose();
          await badBackend.dispose();
        }
        final reopenedOld = FileSystemBackend(oldDir.path);
        final reopenedBadStore = FileSystemBackend(badDir.path);
        final reopenedBad = _CorruptingWrites(reopenedBadStore);
        final again = ChunkedBackendUpgrade(
          oldStore: reopenedOld,
          current: reopenedBad,
        );
        try {
          await chunkedBackendUpgradeDrained(again)
              .boundedStep(_bound, 'the second drain');
          await expectStoreLine(again, chunkedFileSystemObjects);
        } finally {
          await again.dispose();
          await reopenedOld.dispose();
          await reopenedBad.dispose();
          await reopenedBadStore.dispose();
        }
        final goodDir = Directory('${folder.path}/good');
        await goodDir.create();
        final oldAgain = FileSystemBackend(oldDir.path);
        final good = FileSystemBackend(goodDir.path);
        final second = ChunkedBackendUpgrade(oldStore: oldAgain, current: good);
        try {
          await chunkedBackendUpgradeDrained(second)
              .boundedStep(_bound, 'the clean drain');
          await expectStoreLine(second, chunkedFileSystemObjects);
          final fresh = FileSystemBackend(goodDir.path);
          try {
            await expectStoreLine(fresh, chunkedFileSystemObjects);
          } finally {
            await fresh.dispose();
          }
        } finally {
          await second.dispose();
          await oldAgain.dispose();
          await good.dispose();
        }
      }, timeout: t(30));

      test('two instances drain one folder', () async {
        final folder = await makeTempDir('cellar_chunk_two_');
        addTearDown(() => folder.delete(recursive: true));
        await _copyTree(Directory(_fsFixture), Directory('${folder.path}/s'));
        final a = FileSystemBackend('${folder.path}/s');
        final b = FileSystemBackend('${folder.path}/s');
        final ua = ChunkedBackendUpgrade(oldStore: a, current: a);
        final ub = ChunkedBackendUpgrade(oldStore: b, current: b);
        try {
          await Future.wait([
            chunkedBackendUpgradeDrained(ua).boundedStep(_bound, 'drain a'),
            chunkedBackendUpgradeDrained(ub).boundedStep(_bound, 'drain b'),
          ]);
          final fresh = FileSystemBackend('${folder.path}/s');
          try {
            await expectStoreLine(fresh, chunkedFileSystemObjects);
          } finally {
            await fresh.dispose();
          }
        } finally {
          await ua.dispose();
          await ub.dispose();
          await a.dispose();
          await b.dispose();
        }
      }, timeout: t(30));
    },
  );

  group('a reserved name over another instance\'s old object', () {
    test('a write of the name of its manifest is refused', () async {
      final folder = await makeTempDir('cellar_chunk_reserved_');
      addTearDown(() => folder.delete(recursive: true));
      final storeDir = Directory('${folder.path}/store');
      await _copyTree(Directory(_fsFixture), storeDir);
      final old = FileSystemBackend(storeDir.path);
      final gate = Completer<void>();
      final blocked = Completer<void>();
      final backend = FileSystemBackend(storeDir.path);
      final current = _BlockWrites(backend)
        ..gate = gate.future
        ..onBlocked = () {
          if (!blocked.isCompleted) blocked.complete();
        };
      final upgrade = ChunkedBackendUpgrade(oldStore: old, current: current);
      try {
        await blocked.future.boundedStep(_bound, 'the drain reaches its write');
        await expectLater(
          upgrade.write('a-1__manifest', Uint8List.fromList([1])),
          throwsA(isA<InvalidKeyError>()),
        );
      } finally {
        if (!gate.isCompleted) gate.complete();
        await upgrade.dispose();
        await old.dispose();
        await current.dispose();
        await backend.dispose();
      }
    }, timeout: t(30));
  });

  group('a stream left open across dispose', () {
    test(
      'is cancelled without an error, and the next open removes its chunks',
      () async {
        final folder = await makeTempDir('cellar_chunk_pin_');
        addTearDown(() => folder.delete(recursive: true));
        final storeDir = Directory('${folder.path}/store');
        await _copyTree(Directory(_fsFixture), storeDir);
        final curDir = Directory('${folder.path}/cur');
        await curDir.create();
        final old = FileSystemBackend(storeDir.path);
        final current = GatedStore(FileSystemBackend(curDir.path))
          ..refuseWrites = true;
        final up = ChunkedBackendUpgrade(oldStore: old, current: current);
        await chunkedBackendUpgradeDrained(up)
            .boundedStep(_bound, 'the drain skips the object');
        current.refuseWrites = false;
        final paused = PausedStream(up.readStream('b'));
        await paused.ready.boundedStep(_bound, 'the stream pauses');
        await up.delete('b');
        await up.dispose();
        await old.dispose();
        await current.dispose();
        await paused.cancel();

        await current.inner.dispose();
        final oldAgain = FileSystemBackend(storeDir.path);
        final currentAgain = FileSystemBackend(curDir.path);
        final again = ChunkedBackendUpgrade(
          oldStore: oldAgain,
          current: currentAgain,
        );
        await chunkedBackendUpgradeDrained(again)
            .boundedStep(_bound, 'the next drain');
        expect(await again.exists('b'), isFalse);
        final names = await _fileNames(storeDir);
        expect(names.where((n) => n.contains('/b__')), isEmpty);
        await again.dispose();
        await oldAgain.dispose();
        await currentAgain.dispose();
      },
      timeout: t(30),
    );
  });

  group('a crash at every write of one operation on an old object', () {
    for (final op in ['delete', 'deleteStale', 'overwrite', 'move']) {
      test(op, () async {
        final stale = op == 'deleteStale';
        Future<
          ({
            ChunkedBackendUpgrade up,
            StorageBackend old,
            StorageBackend current,
          })
        >
        open(VolatileFileSystem disk) async {
          final old = fileSystemBackendWithSeams('/store', os: disk);
          final current = GatedStore(
            fileSystemBackendWithSeams('/cur', os: disk),
          )..refuseWrites = true;
          final up = ChunkedBackendUpgrade(oldStore: old, current: current);
          await chunkedBackendUpgradeDrained(up)
              .boundedStep(_bound, 'the open drain');
          current.refuseWrites = false;
          if (stale) {
            await current.inner.write('k', Uint8List.fromList([9, 9]));
          }
          return (
            up: up,
            old: old,
            current: current.inner as FileSystemBackend,
          );
        }

        Future<void> run(ChunkedBackendUpgrade up) => switch (op) {
          'overwrite' => up.write('k', Uint8List.fromList([9])),
          'move' => up.replaceMetadata('k', metadata: {'a': 'b'}),
          _ => up.delete('k'),
        };

        var total = 0;
        final clean = await _oldDisk();
        final measured = await open(clean);
        final base = clean.mutations;
        await run(measured.up);
        total = clean.mutations - base;
        await measured.up.dispose();
        await measured.old.dispose();
        await measured.current.dispose();
        expect(total, greaterThan(0));

        for (var nth = 1; nth <= total; nth++) {
          final disk = await _oldDisk();
          final opened = await open(disk);
          disk.throwAt(
            nth,
            const FileSystemException('no room', '/store', OSError('full')),
          );
          try {
            await run(opened.up);
          } on StorageError {
            // The injected fault ends the call where it fired.
          }
          await opened.up.dispose();
          await opened.old.dispose();
          await opened.current.dispose();

          final oldAgain = fileSystemBackendWithSeams('/store', os: disk);
          final curAgain = fileSystemBackendWithSeams('/cur', os: disk);
          final again = ChunkedBackendUpgrade(
            oldStore: oldAgain,
            current: curAgain,
          );
          try {
            await chunkedBackendUpgradeDrained(again)
                .boundedStep(_bound, 'the reopened drain');
            final reason = 'op $op, fault at $nth of $total';
            if (await again.exists('k')) {
              final bytes = await again.read('k');
              final old = Uint8List.fromList([1, 2, 3, 4]);
              final allowed = switch (op) {
                'overwrite' => [
                  old,
                  Uint8List.fromList([9]),
                ],
                'deleteStale' => [
                  Uint8List.fromList([9, 9]),
                ],
                _ => [old],
              };
              expect(
                [for (final a in allowed) a.join(',')],
                contains(bytes.join(',')),
                reason: reason,
              );
            } else {
              expect(
                op == 'delete' || op == 'deleteStale',
                isTrue,
                reason: '$reason: only a delete may leave the key absent',
              );
            }
            final left = <String>[];
            for (final root in ['/store', '/cur']) {
              await for (final entry in disk.listFolder(
                root,
                recursive: true,
              )) {
                if (entry.isFile && entry.path.contains('/k__')) {
                  left.add(entry.path);
                }
              }
            }
            expect(left, isEmpty, reason: reason);
          } finally {
            await again.dispose();
            await oldAgain.dispose();
            await curAgain.dispose();
          }
        }
      }, timeout: t(60));
    }
  });

  group('dispose joins the drain', () {
    test('dispose waits for the drain it started', () async {
      final old = InMemoryBackend();
      await old.write('k__g0__c0', Uint8List.fromList([1, 2, 3, 4]));
      await old.write(
        'k__manifest',
        Uint8List(0),
        const WriteOptions(
          metadata: {'generation': '0', 'chunkCount': '1', 'totalSize': '4'},
        ),
      );
      final probe = _DrainProbe(InMemoryBackend());
      final upgrade = ChunkedBackendUpgrade(oldStore: old, current: probe);
      addTearDown(() async {
        if (!probe.release.isCompleted) probe.release.complete();
        await upgrade.dispose();
        await old.dispose();
        await probe.dispose();
      });
      await probe.blocked.future.boundedStep(_bound, 'the drain writes');
      var disposed = false;
      final disposing = upgrade.dispose().then((_) => disposed = true);
      await eventLoopTurn();
      expect(
        disposed,
        isFalse,
        reason: 'dispose waits for the drain it started',
      );
      probe.release.complete();
      await disposing.boundedStep(_bound, 'dispose ends');
      probe.closed = true;
      expect(probe.callsAfterClose, isEmpty);
    }, timeout: t(30));
  });
}
