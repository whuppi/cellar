// vm-only: copies the folder-tree fixtures with dart:io.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart';
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart'
    show fileSystemBackendWithSeams;
import 'package:cellar/src/backends/file_system/format/file_system_names.dart'
    show pathOf;
import 'package:cellar/src/decorators/chunked_upgrade/chunked_backend_upgrade.dart'
    show chunkedBackendUpgradeDrained;
import 'package:cellar/src/decorators/chunked_upgrade/upgrade/upgrade_drain.dart'
    show chunkedUpgradeRungLog;
import 'package:cellar/src/cellar/lifecycle/eviction_pass.dart'
    show debugBeforeEvictionDelete;
import 'package:cellar/src/decorators/chunked_upgrade/upgrade/upgrade_writes.dart'
    show debugBeforeConditionLock;
import 'package:cellar/src/foundation/event_loop/event_loop.dart';
import 'package:cellar/src/rules/reserved_metadata.dart' show metaCarriedEtag;
import 'package:test/test.dart';

import '../../batteries/chunk_drain_race_battery.dart'
    show GatedStore, PausedStream, writeOldTwoChunks;
import '../../batteries/encrypted_chunk_record.dart';
import '../../harness/test_encryption.dart';
import '../../harness/committed_chunked_store.dart';
import '../../harness/fixture_law.dart';
import '../../harness/hold.dart';
import '../../harness/in_memory_backend.dart';
import '../../harness/step_log.dart';
import '../../harness/temp_dir.dart';
import '../../harness/timeouts.dart';
import '../../harness/volatile_file_system.dart';

final List<ExpectedObject> _chunkedObjects = committedObjects(
  'chunked',
  1,
  holds:
      'a 64 KiB body, a 100000-byte body, an absent content type and a key k3',
  check: (objects) =>
      objects.any((o) => o.size == 65536) &&
      objects.any((o) => o.size == 100000) &&
      objects.any((o) => o.contentType == null) &&
      objects.any((o) => o.key == 'k3'),
);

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

/// Copies the store at [source] onto [disk] under `/store`. With [only], an
/// object's old records are copied for the on-disk names in it and no others.
Future<void> _loadIntoVolatile(
  VolatileFileSystem disk,
  String source, {
  Set<String>? only,
}) async {
  Future<void> visit(Directory dir, String path) async {
    await disk.createFolder(path);
    await for (final entity in dir.list()) {
      final name = entity.uri.pathSegments.where((s) => s.isNotEmpty).last;
      if (entity is Directory) {
        await visit(entity, '$path/$name');
      } else if (entity is File) {
        final relative = entity.path
            .substring(source.length + 1)
            .replaceAll(r'\', '/');
        final record = relative.replaceFirst(_oldLayoutRecord, '');
        if (only == null ||
            !_oldLayoutRecord.hasMatch(relative) ||
            only.contains(record)) {
          await disk.writeFile('$path/$name', await entity.readAsBytes());
        }
      }
    }
  }

  await visit(Directory(source), '/store');
}

/// The chunk layer's old records: a manifest, its meta file and a chunk.
final RegExp _oldLayoutRecord = RegExp(
  r'(__manifest(\.meta\.json)?|__g\d+__c\d+)$',
);

/// Three objects of the seed for the fault sweep: an empty one, the smallest
/// with a body (one chunk) and the largest (several chunks).
List<ExpectedObject> _sweepObjects() {
  final bySize = [..._chunkedObjects]..sort((a, b) => a.size.compareTo(b.size));
  return [
    bySize.firstWhere((o) => o.size == 0),
    bySize.firstWhere((o) => o.size > 0),
    bySize.last,
  ];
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
    await _hold();
    return inner.write(key, bytes, options);
  }

  @override
  Future<void> writeStream(
    String key,
    Stream<List<int>> byteStream, [
    WriteOptions options = const WriteOptions(),
  ]) async {
    await _hold();
    return inner.writeStream(key, byteStream, options);
  }

  Future<void> _hold() async {
    if (gate != null && !blocked) {
      blocked = true;
      onBlocked?.call();
      await gate;
    }
  }
}

/// Counts the whole-body calls, `read` and `write` and not the stream forms,
/// on the keys of one object: its key and its old chunk records.
final class _WholeCalls extends ForwardingBackend {
  _WholeCalls(super.inner, this.object);

  final String object;
  final List<String> calls = [];

  bool _watches(String key) => key == object || key.startsWith('${object}__g');

  @override
  BackendCapabilities get capabilities => inner.capabilities;

  @override
  Future<Uint8List> read(String key) {
    if (_watches(key)) calls.add('read $key');
    return inner.read(key);
  }

  @override
  Future<void> write(
    String key,
    Uint8List bytes, [
    WriteOptions options = const WriteOptions(),
  ]) {
    if (_watches(key)) calls.add('write $key');
    return inner.write(key, bytes, options);
  }
}

/// Removes the manifest [key] from the store on its [atHead]th `head`, before
/// the answer: the record a concurrent instance removed between a check and
/// its read.
final class _ManifestVanishes extends ForwardingBackend {
  _ManifestVanishes(super.inner, this.key, this.atHead);

  final String key;
  final int atHead;
  int heads = 0;

  @override
  BackendCapabilities get capabilities => inner.capabilities;

  @override
  Future<ObjectInfo?> head(String name) async {
    if (name == key && ++heads == atHead) await inner.delete(name);
    return inner.head(name);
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
  Future<void> writeStream(
    String key,
    Stream<List<int>> byteStream, [
    WriteOptions options = const WriteOptions(),
  ]) async {
    _note('write $key');
    if (holding) {
      holding = false;
      blocked.complete();
      await release.future;
    }
    return inner.writeStream(key, byteStream, options);
  }

  @override
  Future<Uint8List> read(String key) async {
    _note('read $key');
    return inner.read(key);
  }

  @override
  Stream<List<int>> readStream(String key) {
    _note('readStream $key');
    return inner.readStream(key);
  }

  @override
  Future<ObjectInfo?> head(String key) async {
    _note('head $key');
    return inner.head(key);
  }
}

/// A backend that is full for its first streamed write and holds the next.
final class _FullThenHeld extends ForwardingBackend {
  _FullThenHeld(super.inner);

  final Hold hold = Hold();
  bool _full = true;

  @override
  BackendCapabilities get capabilities => inner.capabilities;

  @override
  Future<void> writeStream(
    String key,
    Stream<List<int>> byteStream, [
    WriteOptions options = const WriteOptions(),
  ]) async {
    if (_full) {
      _full = false;
      throw StorageFullError(key, cause: 'a full store');
    }
    await hold.arrive();
    return inner.writeStream(key, byteStream, options);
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

/// Checks [store], a store below the layer or a fresh open of one, against
/// [objs]. A drain leaves the name that carries an object's old etag in its
/// metadata, which the layer hides above; below the layer it is data, and the
/// etag is the store's own, so the fixture's etag is not compared here.
Future<void> _expectRaw(StorageBackend store, List<ExpectedObject> objs) async {
  final adjusted = <ExpectedObject>[];
  for (final obj in objs) {
    adjusted.add(await _rawLine(store, obj));
  }
  await expectStoreLine(store, adjusted);
}

/// [obj] as [store] holds it below the layer, for one object the drain moved.
/// The name that carries its etag must hold [carriedEtag], the etag the object
/// had before the drain, exactly: its presence alone is not checked.
Future<void> _expectRawLine(
  StorageBackend store,
  ExpectedObject obj,
  String carriedEtag,
) async {
  final stored = (await store.head(obj.key))?.metadata[metaCarriedEtag];
  expect(
    stored,
    carriedEtag,
    reason: '${obj.key}: the record carries the etag it had before the drain',
  );
  await expectObjectLine(
    store,
    ExpectedObject(
      key: obj.key,
      size: obj.size,
      sha256: obj.sha256,
      contentType: obj.contentType,
      metadata: {...obj.metadata, metaCarriedEtag: carriedEtag},
      lastModified: obj.lastModified,
    ),
  );
}

Future<ExpectedObject> _rawLine(
  StorageBackend store,
  ExpectedObject obj,
) async {
  final carried = (await store.head(obj.key))?.metadata[metaCarriedEtag];
  return ExpectedObject(
    key: obj.key,
    size: obj.size,
    sha256: obj.sha256,
    contentType: obj.contentType,
    metadata: {...obj.metadata, if (carried != null) metaCarriedEtag: carried},
    lastModified: obj.lastModified,
  );
}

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
void runChunkUpgradeTests() {
  tearDown(chunkedUpgradeRungLog.clear);

  test(
    'the inline encrypted chunk record equals committed seed 303 bytes',
    () async {
      final bucket = await committedBucket('chunkedEncrypted', 303);
      expect(
        base64Encode(File('$bucket/k-1__g0__c0').readAsBytesSync()),
        encryptedChunkBodyBase64,
      );
      final meta = (jsonDecode(
        File('$bucket/k-1__manifest.meta.json').readAsStringSync(),
      ) as Map).cast<String, Object?>();
      expect(meta['contentType'], encryptedChunkContentType);
      expect(
        (meta['metadata'] as Map).cast<String, Object?>(),
        encryptedChunkManifestMetadata,
      );
    },
  );

  group('G3: the chunked 1.0.0 fixture', () {
    test(
      'over the file system: reads before any move and after the drain',
      () async {
        final folder = await makeTempDir('cellar_chunk_upgrade_');
        addTearDown(() => folder.delete(recursive: true));
        final oldDir = Directory('${folder.path}/old');
        await _copyTree(Directory(await committedBucket('chunked', 1)), oldDir);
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
          await expectStoreLine(upgrade, _chunkedObjects);
          release.complete();
          await chunkedBackendUpgradeDrained(upgrade)
              .boundedStep(_bound, 'the drain ends');
          await expectStoreLine(upgrade, _chunkedObjects);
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
            await _expectRaw(fresh, _chunkedObjects);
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
        await _copyTree(
          Directory(await committedBucket('chunked', 1)),
          storeDir,
        );
        final old = FileSystemBackend(storeDir.path);
        final current = FileSystemBackend(storeDir.path);
        final upgrade = ChunkedBackendUpgrade(oldStore: old, current: current);
        try {
          await expectStoreLine(upgrade, _chunkedObjects);
          await chunkedBackendUpgradeDrained(upgrade)
              .boundedStep(_bound, 'the drain ends');
          await expectStoreLine(upgrade, _chunkedObjects);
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
      await _copyTree(Directory(await committedBucket('chunked', 1)), storeDir);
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
        await expectStoreLine(upgrade, _chunkedObjects);
        final fresh = FileSystemBackend(storeDir.path);
        try {
          await _expectRaw(fresh, _chunkedObjects);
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
      await _copyTree(Directory(await committedBucket('chunked', 1)), storeDir);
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
        await backend.capabilities.mover!.move('copied', 'moved');
        await upgrade.delete('k3');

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
        ('chunked', await committedBucket('chunked', 1)),
        ('chunkedEncrypted', await committedBucket('chunkedEncrypted', 303)),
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
        final etagsBefore = {
          if (label == 'chunked')
            for (final obj in _chunkedObjects)
              obj.key: (await upgrade.head(obj.key))!.etag!,
        };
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
          if (label == 'chunked') {
            for (final obj in _chunkedObjects) {
              await expectObjectLine(upgrade, obj);
              await _expectRawLine(backend, obj, etagsBefore[obj.key]!);
            }
          }
        } finally {
          await upgrade.dispose();
          await backend.dispose();
        }
      }
    }, timeout: t(60));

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

  group('a name a 1.0.0 manifest keeps for its caller', () {
    final body = Uint8List.fromList([1, 2, 3, 4, 5, 6, 7, 8]);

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

    test('the drain copies the bytes, and a fresh backend verifies its own '
        'checksum of them', () async {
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

    test('the bytes are read and a caller name the manifest kept is carried, '
        'unchecked', () async {
      final r = await rig('kept');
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
            'cellar.crc32': 'deadbeef',
          },
        ),
      );
      final upgrade = ChunkedBackendUpgrade(
        oldStore: r.old,
        current: r.current,
      );
      try {
        expect(await upgrade.read('checked'), body);
        await chunkedBackendUpgradeDrained(upgrade)
            .boundedStep(_bound, 'the drain ends');
        final fresh = FileSystemBackend('${r.folder.path}/cur');
        try {
          expect(await fresh.read('checked'), body);
          final info = await fresh.head('checked');
          expect(info?.metadata['cellar.crc32'], 'deadbeef');
        } finally {
          await fresh.dispose();
        }
      } finally {
        await upgrade.dispose();
        await r.old.dispose();
        await r.current.dispose();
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
        await _copyTree(Directory(await committedBucket('chunked', 1)), oldDir);
        final curDir = Directory('${folder.path}/cur');
        await curDir.create();
        final old = FileSystemBackend(oldDir.path);
        final full = _RefuseWrites(FileSystemBackend(curDir.path));
        final upgrade = ChunkedBackendUpgrade(oldStore: old, current: full);
        try {
          await chunkedBackendUpgradeDrained(upgrade)
              .boundedStep(_bound, 'the blocked drain ends');
          await expectStoreLine(upgrade, _chunkedObjects);
          await upgrade.delete('b');
          expect(await upgrade.exists('b'), isFalse);
          expect(
            [await for (final e in upgrade.walk('')) e.key]..sort(),
            [
              for (final o in _chunkedObjects)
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
            for (final o in _chunkedObjects)
              if (o.key != 'b') o,
          ];
          await _expectRaw(reopened, remaining);
          final fresh = FileSystemBackend(curDir.path);
          try {
            await _expectRaw(fresh, remaining);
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
        final source = await committedBucket('chunked', 1);
        final sweep = _sweepObjects();
        final only = {for (final obj in sweep) pathOf(obj.key).join('/')};
        var disk = VolatileFileSystem();
        await _loadIntoVolatile(disk, source, only: only);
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
          await _loadIntoVolatile(disk, source, only: only);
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
            await _expectRaw(reopened, sweep);
            // A write of each key is K's next write, which reclaims the old
            // chunk records its manifest does not name.
            for (final obj in sweep) {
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
              await _expectRaw(fresh, sweep);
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
        await _copyTree(Directory(await committedBucket('chunked', 1)), oldDir);
        final badDir = Directory('${folder.path}/bad');
        await badDir.create();
        final old = FileSystemBackend(oldDir.path);
        final badBackend = FileSystemBackend(badDir.path);
        final bad = _CorruptingWrites(badBackend);
        final upgrade = ChunkedBackendUpgrade(oldStore: old, current: bad);
        final etagsBefore = {
          for (final o in _chunkedObjects)
            o.key: (await upgrade.head(o.key))!.etag!,
        };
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
          await expectStoreLine(again, _chunkedObjects);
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
          // An empty body is the same bytes whatever the copy does, so the
          // bad copy keeps it and the drain reaps its old record: it lives in
          // the bad folder, and the clean drain moves only the bodies.
          final bodies = [
            for (final o in _chunkedObjects)
              if (o.size > 0) o,
          ];
          final empties = [
            for (final o in _chunkedObjects)
              if (o.size == 0) o,
          ];
          await expectStoreLine(second, bodies);
          final fresh = FileSystemBackend(goodDir.path);
          try {
            await _expectRaw(fresh, bodies);
          } finally {
            await fresh.dispose();
          }
          final inBad = FileSystemBackend(badDir.path);
          try {
            for (final o in empties) {
              await _expectRawLine(inBad, o, etagsBefore[o.key]!);
            }
          } finally {
            await inBad.dispose();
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
        await _copyTree(
          Directory(await committedBucket('chunked', 1)),
          Directory('${folder.path}/s'),
        );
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
            await _expectRaw(fresh, _chunkedObjects);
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

  group(
    'the drain keeps the etag of every object, and conditions on it hold',
    () {
      test('an object has the same etag before the drain and after it, in head '
          'and in a listing', () async {
        final old = InMemoryBackend();
        await writeOldTwoChunks(old, 'a', 0);
        final current = InMemoryBackend();
        final up = ChunkedBackendUpgrade(oldStore: old, current: current);
        try {
          final before = (await up.head('a'))!.etag;
          await chunkedBackendUpgradeDrained(up)
              .boundedStep(_bound, 'the drain ends');
          final after = (await up.head('a'))!;
          expect(after.etag, before);
          expect(after.metadata.containsKey('cellar.carriedEtag'), isFalse);
          final page = await up.listPage('', limit: 10, withInfo: true);
          expect(page.entries.single.info!.etag, before);
        } finally {
          await up.dispose();
          await old.dispose();
          await current.dispose();
        }
      }, timeout: t(20));

      test(
        'a conditional write on the etag read before the drain succeeds',
        () async {
          final old = InMemoryBackend();
          await writeOldTwoChunks(old, 'a', 0);
          final current = InMemoryBackend();
          final up = ChunkedBackendUpgrade(oldStore: old, current: current);
          try {
            final before = (await up.head('a'))!.etag!;
            await chunkedBackendUpgradeDrained(up)
                .boundedStep(_bound, 'the drain ends');
            await up.write(
              'a',
              Uint8List.fromList([9]),
              WriteOptions(ifMatch: before),
            );
            expect(await up.read('a'), [9]);
          } finally {
            await up.dispose();
            await old.dispose();
            await current.dispose();
          }
        },
        timeout: t(20),
      );

      test(
        'a conditional delete on the etag read before the drain succeeds',
        () async {
          final old = InMemoryBackend();
          await writeOldTwoChunks(old, 'a', 0);
          final current = InMemoryBackend();
          final up = ChunkedBackendUpgrade(oldStore: old, current: current);
          try {
            final before = (await up.head('a'))!.etag!;
            await chunkedBackendUpgradeDrained(up)
                .boundedStep(_bound, 'the drain ends');
            await up.delete('a', ifMatch: before);
            expect(await up.exists('a'), isFalse);
          } finally {
            await up.dispose();
            await old.dispose();
            await current.dispose();
          }
        },
        timeout: t(20),
      );

      test('a conditional replaceMetadata on the etag read before the drain '
          'succeeds', () async {
        final old = InMemoryBackend();
        await writeOldTwoChunks(old, 'a', 0);
        final current = InMemoryBackend();
        final up = ChunkedBackendUpgrade(oldStore: old, current: current);
        try {
          final before = (await up.head('a'))!.etag!;
          await chunkedBackendUpgradeDrained(up)
              .boundedStep(_bound, 'the drain ends');
          await up.replaceMetadata('a', metadata: {'m': '1'}, ifMatch: before);
          expect((await up.head('a'))!.metadata, {'m': '1'});
        } finally {
          await up.dispose();
          await old.dispose();
          await current.dispose();
        }
      }, timeout: t(20));

      test('a write by the application after the head fails the conditional '
          'call on the etag read before it', () async {
        final old = InMemoryBackend();
        await writeOldTwoChunks(old, 'a', 0);
        final current = InMemoryBackend();
        final up = ChunkedBackendUpgrade(oldStore: old, current: current);
        try {
          final before = (await up.head('a'))!.etag!;
          await chunkedBackendUpgradeDrained(up)
              .boundedStep(_bound, 'the drain ends');
          await up.write('a', Uint8List.fromList([7]));
          await expectLater(
            up.write(
              'a',
              Uint8List.fromList([8]),
              WriteOptions(ifMatch: before),
            ),
            throwsA(isA<PreconditionFailedError>()),
          );
          expect(await up.read('a'), [7]);
        } finally {
          await up.dispose();
          await old.dispose();
          await current.dispose();
        }
      }, timeout: t(20));

      test(
        'a metadata map that holds the carried name, given to replaceMetadata, '
        'does not keep it: the object takes a new etag',
        () async {
          final old = InMemoryBackend();
          await writeOldTwoChunks(old, 'a', 0);
          final current = InMemoryBackend();
          final up = ChunkedBackendUpgrade(oldStore: old, current: current);
          try {
            final before = (await up.head('a'))!.etag!;
            await chunkedBackendUpgradeDrained(up)
                .boundedStep(_bound, 'the drain ends');
            await up.replaceMetadata(
              'a',
              metadata: {'m': '1', 'cellar.carriedEtag': before},
            );
            final after = (await up.head('a'))!;
            expect(after.etag, isNot(before));
            expect(after.metadata, {'m': '1'});
            expect((await current.head('a'))!.metadata, {'m': '1'});
          } finally {
            await up.dispose();
            await old.dispose();
            await current.dispose();
          }
        },
        timeout: t(20),
      );

      test(
        'a metadata map that holds the carried name, given to write, does not '
        'keep it: the object takes a new etag',
        () async {
          final old = InMemoryBackend();
          await writeOldTwoChunks(old, 'a', 0);
          final current = InMemoryBackend();
          final up = ChunkedBackendUpgrade(oldStore: old, current: current);
          try {
            final before = (await up.head('a'))!.etag!;
            await chunkedBackendUpgradeDrained(up)
                .boundedStep(_bound, 'the drain ends');
            await up.write(
              'a',
              Uint8List.fromList([9]),
              WriteOptions(metadata: {'cellar.carriedEtag': before}),
            );
            expect((await up.head('a'))!.etag, isNot(before));
            expect((await current.head('a'))!.metadata, isEmpty);
          } finally {
            await up.dispose();
            await old.dispose();
            await current.dispose();
          }
        },
        timeout: t(20),
      );
    },
  );

  group('a condition read before a drain that moves the object', () {
    test('a conditional delete on the etag read before a drain that moves the '
        'object succeeds', () async {
      final old = InMemoryBackend();
      await writeOldTwoChunks(old, 'a', 0);
      final current = InMemoryBackend();
      final up = ChunkedBackendUpgrade(oldStore: old, current: current);
      try {
        final before = (await up.head('a'))!.etag!;
        debugBeforeConditionLock = (_) =>
            chunkedBackendUpgradeDrained(up)
                .boundedStep(_bound, 'the drain ends');
        await up.delete('a', ifMatch: before);
        expect(await up.exists('a'), isFalse);
      } finally {
        debugBeforeConditionLock = null;
        await up.dispose();
        await old.dispose();
        await current.dispose();
      }
    }, timeout: t(20));
  });

  group('the scope callers on an etag read before a drain or a write', () {
    for (final encrypted in [false, true]) {
      final stack = encrypted ? 'encrypted' : 'plain';

      Future<
        ({
          Cellar cellar,
          ChunkedBackendUpgrade up,
          InMemoryBackend current,
          InMemoryBackend old,
        })
      >
      rig() async {
        final old = InMemoryBackend();
        await writeOldTwoChunks(old, 'a', 0);
        final current = InMemoryBackend();
        final up = ChunkedBackendUpgrade(oldStore: old, current: current);
        final cellar = Cellar.withBackends({
          'default': encrypted ? encryptedOver(up, bucket: 'default') : up,
        }, defaultBucket: 'default');
        await cellar.open();
        return (cellar: cellar, up: up, current: current, old: old);
      }

      Future<void> close(
        ({
          Cellar cellar,
          ChunkedBackendUpgrade up,
          InMemoryBackend current,
          InMemoryBackend old,
        })
        r,
      ) async {
        debugBeforeConditionLock = null;
        await chunkedBackendUpgradeDrained(r.up)
            .boundedStep(_bound, 'the background drain ends');
        await r.cellar.dispose();
        await r.old.dispose();
        await r.current.dispose();
      }

      test(
        '$stack: move of the source on an etag read before a drain succeeds',
        () async {
          final r = await rig();
          try {
            debugBeforeConditionLock = (_) =>
                chunkedBackendUpgradeDrained(r.up)
                    .boundedStep(_bound, 'the drain ends');
            await r.cellar.move('a', 'z');
            expect(await r.cellar.exists('a'), isFalse);
            expect(await r.cellar.exists('z'), isTrue);
          } finally {
            await close(r);
          }
        },
        timeout: t(30),
      );

      test('$stack: move of the source after a real write fails and keeps the '
          'write', () async {
        final r = await rig();
        try {
          debugBeforeConditionLock = (_) async {
            debugBeforeConditionLock = null;
            await r.up.write('a', Uint8List.fromList([9]));
          };
          await expectLater(
            r.cellar.move('a', 'z'),
            throwsA(isA<PreconditionFailedError>()),
          );
          expect(await r.cellar.read('a'), [9]);
        } finally {
          await close(r);
        }
      }, timeout: t(30));

      test(
        '$stack: patchMetadata on an etag read before a drain succeeds',
        () async {
          final r = await rig();
          try {
            final before = (await r.cellar.head('a'))!.etag!;
            debugBeforeConditionLock = (_) =>
                chunkedBackendUpgradeDrained(r.up)
                    .boundedStep(_bound, 'the drain ends');
            await r.cellar.patchMetadata('a', set: {'m': '1'}, ifMatch: before);
            expect((await r.cellar.head('a'))!.metadata, {'m': '1'});
          } finally {
            await close(r);
          }
        },
        timeout: t(30),
      );

      test(
        '$stack: patchMetadata on an etag read before a real write fails',
        () async {
          final r = await rig();
          try {
            final before = (await r.cellar.head('a'))!.etag!;
            debugBeforeConditionLock = (_) async {
              debugBeforeConditionLock = null;
              await r.up.write('a', Uint8List.fromList([9]));
            };
            await expectLater(
              r.cellar.patchMetadata('a', set: {'m': '1'}, ifMatch: before),
              throwsA(isA<PreconditionFailedError>()),
            );
            expect(await r.cellar.read('a'), [9]);
          } finally {
            await close(r);
          }
        },
        timeout: t(30),
      );
    }
  });

  group(
    'the eviction and moveBucket callers on an etag read before a drain',
    () {
      Future<
        ({
          Cellar cellar,
          ChunkedBackendUpgrade up,
          InMemoryBackend old,
          InMemoryBackend current,
          InMemoryBackend other,
        })
      >
      rig({required int maxBytes}) async {
        final old = InMemoryBackend();
        await writeOldTwoChunks(old, 'a', 0);
        final current = InMemoryBackend();
        final up = ChunkedBackendUpgrade(oldStore: old, current: current);
        final other = InMemoryBackend();
        final cellar = Cellar.withBackends(
          {'default': up, 'other': other},
          defaultBucket: 'default',
          lifecycles: {
            'default': Lifecycle(
              maxBytes: maxBytes,
              runInterval: const Duration(days: 30),
            ),
          },
        );
        await cellar.open();
        return (
          cellar: cellar,
          up: up,
          old: old,
          current: current,
          other: other,
        );
      }

      Future<void> close(
        ({
          Cellar cellar,
          ChunkedBackendUpgrade up,
          InMemoryBackend old,
          InMemoryBackend current,
          InMemoryBackend other,
        })
        r,
      ) async {
        debugBeforeEvictionDelete = null;
        debugBeforeConditionLock = null;
        await chunkedBackendUpgradeDrained(r.up)
            .boundedStep(_bound, 'the background drain ends');
        await r.cellar.dispose();
        await r.old.dispose();
        await r.current.dispose();
        await r.other.dispose();
      }

      test('an eviction deletes on the etag read before a drain that moves the '
          'object', () async {
        final r = await rig(maxBytes: 1);
        try {
          final before = (await r.up.head('a'))!.etag!;
          debugBeforeEvictionDelete = (_) =>
              chunkedBackendUpgradeDrained(r.up)
                  .boundedStep(_bound, 'the drain ends');
          await r.cellar.runLifecycle();
          expect(await r.up.exists('a'), isFalse, reason: 'etag $before');
        } finally {
          await close(r);
        }
      }, timeout: t(30));

      test('an eviction after a real write keeps the write', () async {
        final r = await rig(maxBytes: 1);
        try {
          debugBeforeEvictionDelete = (_) async {
            debugBeforeEvictionDelete = null;
            await r.up.write('a', Uint8List.fromList([9]));
          };
          await r.cellar.runLifecycle();
          expect(await r.up.read('a'), [9]);
        } finally {
          await close(r);
        }
      }, timeout: t(30));

      test('moveBucket deletes its source on the etag read before a drain that '
          'moves the object', () async {
        final r = await rig(maxBytes: 1 << 30);
        try {
          debugBeforeConditionLock = (_) =>
              chunkedBackendUpgradeDrained(r.up)
                  .boundedStep(_bound, 'the drain ends');
          await r.cellar.moveBucket(fromBucket: 'default', toBucket: 'other');
          expect(await r.up.exists('a'), isFalse);
          expect(await r.other.exists('a'), isTrue);
        } finally {
          await close(r);
        }
      }, timeout: t(30));

      test('moveBucket after a real write fails and keeps the write', () async {
        final r = await rig(maxBytes: 1 << 30);
        try {
          debugBeforeConditionLock = (_) async {
            debugBeforeConditionLock = null;
            await r.up.write('a', Uint8List.fromList([9]));
          };
          await expectLater(
            r.cellar.moveBucket(fromBucket: 'default', toBucket: 'other'),
            throwsA(isA<PreconditionFailedError>()),
          );
          expect(await r.up.read('a'), [9]);
        } finally {
          await close(r);
        }
      }, timeout: t(30));
    },
  );

  group('the store after a drain, opened with and without the layer', () {
    for (final encrypted in [false, true]) {
      final stack = encrypted ? 'encrypted' : 'plain';

      Cellar scopeOver(StorageBackend backend) => Cellar.withBackends({
        'default': encrypted
            ? encryptedOver(backend, bucket: 'default')
            : backend,
      }, defaultBucket: 'default');

      test('$stack: opened without the layer, a conditional write on the etag '
          'from before the drain fails and changes nothing', () async {
        final old = InMemoryBackend();
        await writeOldTwoChunks(old, 'a', 0);
        final current = InMemoryBackend();
        final up = ChunkedBackendUpgrade(oldStore: old, current: current);
        try {
          final before = (await up.head('a'))!.etag!;
          await chunkedBackendUpgradeDrained(up)
              .boundedStep(_bound, 'the drain ends');
          final plain = scopeOver(current);
          await plain.open();
          expect((await plain.head('a'))!.etag, isNot(before));
          expect(
            (await plain.head('a'))!.metadata.keys
                .where((k) => k.startsWith('cellar.')),
            isEmpty,
          );
          await expectLater(
            plain.write('a', Uint8List.fromList([9]), ifMatch: before),
            throwsA(isA<PreconditionFailedError>()),
          );
          expect(await plain.read('a'), [1, 2, 3, 4]);
          await plain.dispose();
        } finally {
          await up.dispose();
          await old.dispose();
          await current.dispose();
        }
      }, timeout: t(30));

      test('$stack: a patchMetadata on a moved object gives a new etag and the '
          'store no longer holds the carried name', () async {
        final old = InMemoryBackend();
        await writeOldTwoChunks(old, 'a', 0);
        final current = InMemoryBackend();
        final up = ChunkedBackendUpgrade(oldStore: old, current: current);
        final cellar = scopeOver(up);
        try {
          await cellar.open();
          final before = (await cellar.head('a'))!.etag!;
          await chunkedBackendUpgradeDrained(up)
              .boundedStep(_bound, 'the drain ends');
          await cellar.patchMetadata('a', set: {'m': '1'});
          expect((await cellar.head('a'))!.etag, isNot(before));
          expect(
            (await current.head('a'))!.metadata
                .containsKey('cellar.carriedEtag'),
            isFalse,
          );
        } finally {
          await cellar.dispose();
          await old.dispose();
          await current.dispose();
        }
      }, timeout: t(30));

      test(
        '$stack: through a scope, no metadata name begins with cellar.',
        () async {
          final old = InMemoryBackend();
          await writeOldTwoChunks(old, 'a', 0);
          final current = InMemoryBackend();
          final up = ChunkedBackendUpgrade(oldStore: old, current: current);
          final cellar = scopeOver(up);
          try {
            await cellar.open();
            await chunkedBackendUpgradeDrained(up)
                .boundedStep(_bound, 'the drain ends');
            final info = await cellar.head('a');
            expect(
              info!.metadata.keys.where((k) => k.startsWith('cellar.')),
              isEmpty,
            );
          } finally {
            await cellar.dispose();
            await old.dispose();
            await current.dispose();
          }
        },
        timeout: t(30),
      );
    }
  });

  group('a copy of an object the drain moved', () {
    test(
      'keeps the etag the source had before the drain, and its bytes',
      () async {
        final old = InMemoryBackend();
        await writeOldTwoChunks(old, 'a', 0);
        final current = InMemoryBackend();
        final up = ChunkedBackendUpgrade(oldStore: old, current: current);
        try {
          final before = (await up.head('a'))!.etag;
          await chunkedBackendUpgradeDrained(up)
              .boundedStep(_bound, 'the drain ends');
          await up.copy('a', 'b');
          expect((await up.head('b'))!.etag, before);
          expect(await up.read('b'), [1, 2, 3, 4]);
          await up.delete('b', ifMatch: before);
          expect(await up.exists('b'), isFalse);
          expect((await up.head('a'))!.etag, before);
        } finally {
          await up.dispose();
          await old.dispose();
          await current.dispose();
        }
      },
      timeout: t(20),
    );
  });

  group('a 1.0.0 object whose own metadata holds a cellar. name', () {
    Future<InMemoryBackend> oldWithUserName() async {
      final old = InMemoryBackend();
      await old.write('a__g0__c0', Uint8List.fromList([1, 2]));
      await old.write(
        'a__manifest',
        Uint8List(0),
        WriteOptions(
          metadata: {
            'generation': '0',
            'chunkCount': '1',
            'totalSize': '2',
            'cellar.carriedEtag': 'deadbeef',
          },
        ),
      );
      return old;
    }

    test('is never read as the etag the drain carried', () async {
      final old = await oldWithUserName();
      final current = InMemoryBackend();
      final up = ChunkedBackendUpgrade(oldStore: old, current: current);
      try {
        final info = (await up.head('a'))!;
        expect(info.etag, isNot('deadbeef'));
        expect(info.metadata.containsKey('cellar.carriedEtag'), isFalse);
      } finally {
        await up.dispose();
        await old.dispose();
        await current.dispose();
      }
    }, timeout: t(20));

    test('stays in the old layout when the drain runs, with its etag and its '
        'metadata unchanged', () async {
      final old = await oldWithUserName();
      final current = InMemoryBackend();
      final up = ChunkedBackendUpgrade(oldStore: old, current: current);
      try {
        final before = (await up.head('a'))!.etag;
        await chunkedBackendUpgradeDrained(up)
            .boundedStep(_bound, 'the drain ends');
        expect(await current.head('a'), isNull);
        expect(await old.head('a__manifest'), isNotNull);
        expect((await up.head('a'))!.etag, before);
        expect(
          (await old.head('a__manifest'))!.metadata['cellar.carriedEtag'],
          'deadbeef',
        );
      } finally {
        await up.dispose();
        await old.dispose();
        await current.dispose();
      }
    }, timeout: t(20));
  });

  group(
    'the drain streams, and a write over a 1.0.0 object keeps its chunk size',
    () {
      test('the drain moves a two-chunk object by streams only', () async {
        final oldInner = InMemoryBackend();
        await writeOldTwoChunks(oldInner, 'big', 0);
        final old = _WholeCalls(oldInner, 'big');
        final currentInner = InMemoryBackend();
        final current = _WholeCalls(currentInner, 'big');
        final upgrade = ChunkedBackendUpgrade(oldStore: old, current: current);
        try {
          await chunkedBackendUpgradeDrained(upgrade)
              .boundedStep(_bound, 'the drain ends');
          expect(old.calls, isEmpty, reason: 'whole reads of the old chunks');
          expect(current.calls, isEmpty, reason: 'whole writes of the copy');
          expect(await upgrade.read('big'), Uint8List.fromList([1, 2, 3, 4]));
        } finally {
          await upgrade.dispose();
          await oldInner.dispose();
          await currentInner.dispose();
        }
      }, timeout: t(20));

      test('a write over a 1.0.0 object takes the chunk size of the object it '
          'replaces', () async {
        final store = InMemoryBackend();
        await writeOldTwoChunks(store, 'z__g1__c0', 1);
        final upgrade = ChunkedBackendUpgrade(oldStore: store, current: store);
        try {
          await upgrade.write('z__g1__c0', Uint8List.fromList([5, 6, 7, 8, 9]));
          expect((await store.head('z__g1__c0__g2__c0'))?.size, 2);
          expect((await store.head('z__g1__c0__g2__c1'))?.size, 2);
          expect((await store.head('z__g1__c0__g2__c2'))?.size, 1);
          expect(
            (await store.head('z__g1__c0__manifest'))?.metadata['chunkCount'],
            '3',
          );
        } finally {
          await upgrade.dispose();
          await store.dispose();
        }
      }, timeout: t(20));

      test('a manifest removed between the check and its read is refused, and '
          'no manifest is written', () async {
        final inner = InMemoryBackend();
        await writeOldTwoChunks(inner, 'z__g1__c0', 1);
        final store = _ManifestVanishes(inner, 'z__g1__c0__manifest', 3);
        final upgrade = ChunkedBackendUpgrade(oldStore: store, current: store);
        try {
          await expectLater(
            upgrade.write('z__g1__c0', Uint8List.fromList([5])),
            throwsA(isA<InvalidKeyError>()),
          );
          expect(await inner.head('z__g1__c0__manifest'), isNull);
          expect(await inner.head('z__g1__c0__g2__c0'), isNull);
        } finally {
          await upgrade.dispose();
          await inner.dispose();
        }
      }, timeout: t(20));
    },
  );

  group('a reserved name over another instance\'s old object', () {
    test('a write of the name of its manifest is refused', () async {
      final folder = await makeTempDir('cellar_chunk_reserved_');
      addTearDown(() => folder.delete(recursive: true));
      final storeDir = Directory('${folder.path}/store');
      await _copyTree(Directory(await committedBucket('chunked', 1)), storeDir);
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
          upgrade.write('k3__manifest', Uint8List.fromList([1])),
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
        await _copyTree(
          Directory(await committedBucket('chunked', 1)),
          storeDir,
        );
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

  test(
    'two sweeps asked for together both wait for the drain that runs again',
    () async {
      final old = InMemoryBackend();
      await old.write('k__g0__c0', Uint8List.fromList([1, 2, 3, 4]));
      await old.write(
        'k__manifest',
        Uint8List(0),
        const WriteOptions(
          metadata: {'generation': '0', 'chunkCount': '1', 'totalSize': '4'},
        ),
      );
      final current = _FullThenHeld(InMemoryBackend());
      final upgrade = ChunkedBackendUpgrade(oldStore: old, current: current);
      addTearDown(() async {
        current.hold.release();
        await upgrade.dispose();
      });
      await chunkedBackendUpgradeDrained(upgrade);
      final sweeper = upgrade.capabilities.leftovers!;
      final ended = <int>[];
      final sweeps = [
        for (final n in [1, 2]) sweeper.sweep().then((_) => ended.add(n)),
      ];
      await current.hold.reached.boundedStep(_bound, 'the drain writes');
      for (var i = 0; i < 20; i++) {
        await eventLoopTurn();
      }
      expect(ended, isEmpty, reason: 'the drain still runs');
      current.hold.release();
      await Future.wait(sweeps).boundedStep(_bound, 'the sweeps end');
    },
    timeout: t(30),
  );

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
