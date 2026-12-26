/// What is the file system's own in the two calls that rewrite an object's
/// record: a move that gives the destination other metadata, and the stamp of
/// cellar's own names. What a power cut may leave of them is in
/// file_system_power_cut_battery.dart.
library;

import 'dart:convert';
import 'dart:io' show FileSystemException;
import 'dart:typed_data';

import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:cellar/src/contract/capabilities/cellar_names_stamper.dart';
import 'package:cellar/src/contract/capabilities/object_mover.dart';
import 'package:cellar/src/contract/capabilities/stored_bytes.dart';
import 'package:cellar/src/contract/durability.dart';
import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/contract/write_options.dart';
import 'package:cellar/src/rules/key_validation.dart' show sidecarSuffix;
import 'package:test/test.dart';

import '../../harness/volatile_file_system.dart';

const _root = '/store';
const _name = 'cellar.test';

Uint8List _bytes(String text) => Uint8List.fromList(utf8.encode(text));

/// A disk that records the flushes it is asked for, by level, and refuses a
/// full flush when [refusesFull] is set, as a volume that has none does.
final class _FlushLog extends VolatileFileSystem {
  _FlushLog({super.flushModel});

  /// Each flush of folders, as its level and the folders.
  final List<String> folderFlushes = [];
  final List<Durability> fileFlushes = [];
  bool refusesFull = false;

  @override
  Future<void> flush({
    required List<String> files,
    required List<String> folders,
    required Durability level,
  }) async {
    if (refusesFull && level == Durability.strict) {
      throw FileSystemException('no full flush', folders.firstOrNull);
    }
    if (files.isNotEmpty) fileFlushes.add(level);
    if (folders.isNotEmpty) folderFlushes.add('${level.name} $folders');
    await super.flush(files: files, folders: folders, level: level);
  }

  @override
  bool isFlushRefusal(FileSystemException error) =>
      error.message == 'no full flush' || super.isFlushRefusal(error);
}

/// Every file of [disk] outside the reserved folder, with its bytes and time,
/// and every folder.
Future<Map<String, String>> _filesOf(VolatileFileSystem disk) async => {
  await for (final entry in disk.listFolder(_root, recursive: true))
    if (!entry.path.contains('/.cellar'))
      entry.path: switch (await disk.statFile(entry.path)) {
        null => 'folder',
        final facts =>
          '${facts.modified.microsecondsSinceEpoch} '
              '${await disk.readFile(entry.path)}',
      },
};

MetadataRewritingMover _moverOf(FileSystemBackend store) =>
    store.capabilities.mover! as MetadataRewritingMover;

CellarNamesStamper _stamperOf(FileSystemBackend store) =>
    store.capabilities.ageStamps! as CellarNamesStamper;

Map<String, String> _next(Map<String, String> metadata) => {
  ...metadata,
  _name: 'next',
};

void registerFileSystemRecordRewriteTests() {
  group('a move that rewrites the metadata', () {
    test('is refused by its rewrite before anything changes', () async {
      final disk = VolatileFileSystem();
      final store = fileSystemBackendWithSeams(_root, os: disk);
      await store.write('k', _bytes('moved'), _with({'a': '1'}));
      await store.write('l', _bytes('stays'), _with({'b': '2'}));
      final before = await _filesOf(disk);
      final reports = <StoredBytesReport>[];
      addTearDown(store.capabilities.storedBytes!.listen(reports.add));
      final mutations = disk.mutations;

      for (final dest in ['l', 'new/folder/l']) {
        await expectLater(
          _moverOf(store).moveRewritingMetadata(
            'k',
            dest,
            (metadata) => throw const _Refused(),
          ),
          throwsA(isA<_Refused>()),
        );
      }

      expect(await _filesOf(disk), before);
      // The locks of a change are the only calls that reach the disk.
      expect(disk.mutations - mutations, lessThanOrEqualTo(4));
      expect(reports, isEmpty);

      await _moverOf(store).moveRewritingMetadata('k', 'l', _next);
      expect((await store.head('l'))!.metadata, {'a': '1', _name: 'next'});
      expect(await store.exists('k'), isFalse);
    });

    test(
      'keeps the fields of the record that this build does not know',
      () async {
        final disk = VolatileFileSystem();
        final store = fileSystemBackendWithSeams(_root, os: disk);
        await store.write('k', _bytes('moved'), _with({'a': '1'}));
        await _addUnknownFields(disk, 'k');

        await _moverOf(store).moveRewritingMetadata('k', 'l', _next);

        final record = await _recordOf(disk, 'l');
        expect(record['later'], 'top');
        expect((record['body']! as Map)['later'], 'body');
        expect(record['metadata'], {'a': '1', _name: 'next'});
      },
    );
  });

  group('the stamp of cellar\'s own names', () {
    test('writes the metadata alone into the record', () async {
      final disk = VolatileFileSystem();
      final store = fileSystemBackendWithSeams(_root, os: disk, checksum: true);
      await store.write(
        'k',
        _bytes('body'),
        WriteOptions(
          contentType: 'a/b',
          metadata: const {'a': '1', _name: 'first'},
          agedFrom: DateTime.utc(2020),
        ),
      );
      await _addUnknownFields(disk, 'k');
      // The entry of the object the write replaced is of no use once the body
      // is in place, and a stamp of either kind leaves it out.
      final before = await _recordOf(disk, 'k')
        ..remove('previous');
      final etag = (await store.head('k'))!.etag;

      await _stamperOf(store).stampCellarNames('k', _next, ifMatch: etag);

      expect(await _recordOf(disk, 'k'), {
        ...before,
        'metadata': {'a': '1', _name: 'next'},
      });
    });

    test('keeps the weak etag of an object that has no rev', () async {
      final disk = VolatileFileSystem();
      final store = fileSystemBackendWithSeams(_root, os: disk);
      await store.write('other', _bytes('x'));
      await disk.writeFile('$_root/none', _bytes('no record'));
      await disk.writeFile('$_root/old', _bytes('a record of 1.0.0'));
      await disk.writeFile(
        '$_root/old$sidecarSuffix',
        _bytes('{"contentType":"a/b","metadata":{"a":"1"}}'),
      );
      for (final key in ['none', 'old']) {
        final before = (await store.head(key))!;
        await _stamperOf(store)
            .stampCellarNames(key, _next, ifMatch: before.etag);
        final after = (await store.head(key))!;
        expect(after.etag, before.etag, reason: key);
        expect(after.lastModified, before.lastModified, reason: key);
        expect(after.contentType, before.contentType, reason: key);
        expect(after.metadata, _next(before.metadata), reason: key);
      }
    });

    test('is refused by its rewrite before the record changes', () async {
      final disk = VolatileFileSystem();
      final store = fileSystemBackendWithSeams(_root, os: disk);
      await store.write('k', _bytes('body'), _with({'a': '1', _name: 'first'}));
      final before = await _filesOf(disk);
      final rewrites = <String, Map<String, String> Function()>{
        'changes': () => {'a': '2', _name: 'next'},
        'removes': () => {_name: 'next'},
        'adds': () => {'a': '1', 'b': '2', _name: 'next'},
      };
      for (final MapEntry(key: what, value: answer) in rewrites.entries) {
        await expectLater(
          _stamperOf(store).stampCellarNames('k', (_) => answer()),
          throwsStateError,
          reason: '$what a name of the application',
        );
      }
      await expectLater(
        _stamperOf(store).stampCellarNames('k', (_) => throw const _Refused()),
        throwsA(isA<_Refused>()),
      );
      expect(await _filesOf(disk), before);
    });

    test('of a missing object is refused', () async {
      final store = fileSystemBackendWithSeams(_root, os: VolatileFileSystem());
      await store.write('other', _bytes('x'));
      await expectLater(
        _stamperOf(store).stampCellarNames('k', _next),
        throwsA(isA<ObjectNotFoundError>()),
      );
      await expectLater(
        _stamperOf(store).stampCellarNames('k', _next, ifMatch: 'e'),
        throwsA(isA<PreconditionFailedError>()),
      );
    });

    test('of a damaged record is refused, and asks for no rewrite', () async {
      final disk = VolatileFileSystem();
      final store = fileSystemBackendWithSeams(_root, os: disk);
      await store.write('k', _bytes('body'), _with({'a': '1', _name: 'first'}));
      await disk.writeFile('$_root/k$sidecarSuffix', _bytes('{"v":1,"meta'));
      final etag = (await store.head('k'))!.etag;
      final before = await _filesOf(disk);

      for (final ifMatch in [null, etag, 'another']) {
        await expectLater(
          _stamperOf(store).stampCellarNames(
            'k',
            (_) => fail('a rewrite was asked for'),
            ifMatch: ifMatch,
          ),
          throwsA(isA<CorruptedObjectError>().having((e) => e.key, 'key', 'k')),
          reason: 'ifMatch: $ifMatch',
        );
      }
      expect(await _filesOf(disk), before);
    });

    Future<_FlushLog> stamped({
      required Durability level,
      required bool durable,
      required FlushModel flushes,
    }) async {
      final disk = _FlushLog(flushModel: flushes);
      final store = fileSystemBackendWithSeams(
        _root,
        os: disk,
        durability: level,
      );
      await store.write('d/k', _bytes('body'));
      disk.folderFlushes.clear();
      disk.fileFlushes.clear();
      await _stamperOf(store).stampCellarNames('d/k', _next, durable: durable);
      expect((await store.head('d/k'))!.metadata, {_name: 'next'});
      return disk;
    }

    const chain = '[$_root/d, $_root]';

    test('flushes in full at relaxed only where a flush orders and no '
        'more, and only when it is durable', () async {
      final barrier = await stamped(
        level: Durability.relaxed,
        durable: true,
        flushes: FlushModel.barrier,
      );
      expect(barrier.fileFlushes, [Durability.relaxed]);
      expect(barrier.folderFlushes, ['relaxed $chain', 'strict $chain']);
      for (final (durable, model, folders) in [
        (false, FlushModel.barrier, '[$_root/d]'),
        (true, FlushModel.durable, chain),
      ]) {
        final disk = await stamped(
          level: Durability.relaxed,
          durable: durable,
          flushes: model,
        );
        expect(disk.folderFlushes, [
          'relaxed $folders',
        ], reason: 'durable: $durable on $model');
      }
    });

    test('flushes once at strict, as a write does', () async {
      final disk = await stamped(
        level: Durability.strict,
        durable: true,
        flushes: FlushModel.barrier,
      );
      expect(disk.fileFlushes, [Durability.strict]);
      expect(disk.folderFlushes, ['strict $chain']);
    });

    for (final level in Durability.values) {
      test('on a volume with no full flush ends as a write of the same '
          'bucket does, ${level.name}', () async {
        final disk = _FlushLog(flushModel: FlushModel.barrier);
        final seeding = fileSystemBackendWithSeams(_root, os: disk);
        await seeding.write('d/k', _bytes('body'), _with({_name: 'first'}));
        await seeding.dispose();
        final store = fileSystemBackendWithSeams(
          _root,
          os: disk,
          durability: level,
        );
        addTearDown(store.dispose);
        // The first write of an instance flushes the folders above the bucket.
        if (level == Durability.relaxed) await store.write('x', _bytes('x'));
        disk.refusesFull = true;

        /// How [call] ended, and the last flush of folders it made.
        Future<(Type?, String?)> outcome(Future<void> Function() call) async {
          disk.folderFlushes.clear();
          Type? thrown;
          try {
            await call();
          } on StorageError catch (error) {
            thrown = error.runtimeType;
          }
          return (thrown, disk.folderFlushes.lastOrNull);
        }

        final write = await outcome(() => store.write('d/w', _bytes('body')));
        final stamp = await outcome(
          () => _stamperOf(store).stampCellarNames('d/k', _next),
        );

        expect(
          write,
          level == Durability.strict
              ? (WriteError, null)
              : (null, 'relaxed $chain'),
        );
        expect(stamp, write);
        expect((await store.head('d/k'))!.metadata, {
          _name: level == Durability.strict ? 'first' : 'next',
        });
      });
    }
  });
}

WriteOptions _with(Map<String, String> metadata) =>
    WriteOptions(metadata: metadata);

/// What a rewrite throws in these tests.
final class _Refused implements Exception {
  const _Refused();
}

Future<Map<String, Object?>> _recordOf(
  VolatileFileSystem disk,
  String key,
) async =>
    jsonDecode(utf8.decode(await disk.readFile('$_root/$key$sidecarSuffix')))
        as Map<String, Object?>;

/// Adds a field a later build may write to the record of [key] and to its
/// body's identity.
Future<void> _addUnknownFields(VolatileFileSystem disk, String key) async {
  final record = await _recordOf(disk, key);
  final body = record['body']! as Map<String, Object?>;
  await disk.writeFile(
    '$_root/$key$sidecarSuffix',
    _bytes(
      jsonEncode({
        ...record,
        'body': {...body, 'later': 'body'},
        'later': 'top',
      }),
    ),
  );
}
