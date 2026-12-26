/// The filesystem store's ladder over the volatile disk: the format mark file
/// (absent reads as version 1; the first write writes version 2; a present
/// mark that cannot be read throws), and a store that already carries the
/// current mark runs no rung.
library;

import 'dart:convert';
import 'dart:io' show FileSystemException;
import 'dart:typed_data';

import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:cellar/src/backends/file_system/format/file_system_ladder.dart';
import 'package:cellar/src/backends/file_system/format/file_system_names_rung.dart';
import 'package:cellar/src/backends/file_system/os/spec_checked_os.dart';
import 'package:cellar/src/backends/file_system/store/commit_gate.dart'
    show mayChangeForTesting;
import 'package:cellar/src/contract/durability.dart';
import 'package:cellar/src/contract/errors.dart'
    show
        CorruptedRecordError,
        IncompatibleStoreError,
        ObjectNotFoundError,
        WriteError;
import 'package:cellar/src/rules/key_validation.dart' show encryptedStateKey;
import 'package:test/test.dart';

import '../../harness/test_encryption.dart';
import '../../harness/fake_encryptor.dart';
import '../../harness/volatile_file_system.dart';

const String _mark = '/store/.cellar/$formatMarkName';

Uint8List _bytes(int length) =>
    Uint8List.fromList([for (var i = 0; i < length; i++) i + 1]);

Future<Map<String, Object?>> _markOf(
  VolatileFileSystem disk,
  String path,
) async => (jsonDecode(utf8.decode(await disk.readFile(path))) as Map)
    .cast<String, Object?>();

final class _RefusesFormatDisk extends VolatileFileSystem {
  bool refuse = true;

  @override
  Future<void> writeFile(String path, Uint8List bytes) async {
    if (refuse &&
        (path.endsWith('/$formatMarkName') ||
            formatMarkTempName.hasMatch(path.split('/').last))) {
      throw FileSystemException('no room for the mark', path);
    }
    return super.writeFile(path, bytes);
  }
}

/// Refuses the object's own temp, so its commit fails after the mark is written.
final class _RefusesObjectDisk extends VolatileFileSystem {
  @override
  Future<void> writeFile(String path, Uint8List bytes) async {
    if (path.contains(FileSystemBackend.writeTempSuffix)) {
      throw FileSystemException('no room for the object', path);
    }
    return super.writeFile(path, bytes);
  }
}

/// Every file under [root], with its bytes.
Future<Map<String, Uint8List>> _filesUnder(
  VolatileFileSystem disk,
  String root,
) async {
  final files = <String, Uint8List>{};
  await for (final entry in disk.listFolder(root, recursive: true)) {
    if (entry.isFile) files[entry.path] = await disk.readFile(entry.path);
  }
  return files;
}

void registerFileSystemMigrationsTests() {
  group('the filesystem schema ladder', () {
    tearDown(fileSystemSchemaRungLog.clear);

    test('its rungs cover every version to the current one with no gap', () {
      expect(fileSystemSchemaRungVersions.first, 1);
      expect(fileSystemSchemaRungVersions.last, fileSystemFormatVersion);
      for (var i = 1; i < fileSystemSchemaRungVersions.length; i++) {
        expect(
          fileSystemSchemaRungVersions[i],
          fileSystemSchemaRungVersions[i - 1] + 1,
          reason: 'no gap in the ladder',
        );
      }
    });

    test('the names rung writes no mark when a flush of its own fails, and the '
        'names are at their new spelling', () async {
      Future<VolatileFileSystem> capitalStore() async {
        final disk = VolatileFileSystem(now: () => DateTime.utc(2026));
        await disk.createFolder('/store');
        await disk.writeFile(
          '/store/aA',
          Uint8List.fromList(utf8.encode('upper')),
        );
        await disk.writeFile(
          '/store/aA.meta.json',
          Uint8List.fromList(
            utf8.encode(
              jsonEncode({
                'contentType': 'text/plain',
                'metadata': {'a': '1'},
              }),
            ),
          ),
        );
        return disk;
      }

      // The rung's own flushes, counted on a disk that never fails.
      final probe = await capitalStore();
      final rung = FileSystemNamesRung(
        os: SpecCheckedFileSystemOs(probe, base: '/store'),
        folder: '/store',
        durability: Durability.relaxed,
      );
      final beforeRung = probe.flushCount;
      await rung.renameAll(
        mayChangeForTesting(SpecCheckedFileSystemOs(probe, base: '/store')),
      );
      final n = probe.flushCount - beforeRung;
      expect(n, greaterThan(0), reason: 'the rung made no flush');

      // The last flush of the rung fails: the open must not write the mark.
      final disk = await capitalStore();
      final notices = <String>[];
      disk.throwAtFlush(
        n,
        FileSystemException('injected flush failure', '/store'),
      );
      final backend = fileSystemBackendWithSeams(
        '/store',
        os: disk,
        onNotice: (notice) => notices.add(notice.message),
      );
      fileSystemSchemaRungLog.clear();
      await backend.head('aA');
      expect(
        await backend.read('aA'),
        Uint8List.fromList(utf8.encode('upper')),
        reason: 'the object does not read back',
      );
      expect(
        await disk.fileExists('/store/.cellar/format'),
        isFalse,
        reason: 'the mark was written after the rung\'s last flush failed',
      );
      expect(fileSystemSchemaRungLog, ['to:2'], reason: 'the rung did not run');
      expect(
        notices.where((notice) => notice.contains('stay under')),
        isEmpty,
        reason: 'a notice says names were kept',
      );

      // A failure at any earlier flush of the rung writes no mark either.
      for (var k = 1; k < n; k++) {
        final earlier = await capitalStore();
        earlier.throwAtFlush(
          k,
          FileSystemException('injected flush failure', '/store'),
        );
        final earlierBackend = fileSystemBackendWithSeams(
          '/store',
          os: earlier,
        );
        try {
          await earlierBackend.head('aA');
        } on Object {
          // The failure may fail the open; the mark is what is checked.
        }
        expect(
          await earlier.fileExists('/store/.cellar/format'),
          isFalse,
          reason:
              'a flush of the rung failed at $k of $n, and a mark was written',
        );
      }

      // A later open with no fault writes the mark.
      final again = fileSystemBackendWithSeams('/store', os: disk);
      addTearDown(again.dispose);
      await again.write('probe', Uint8List.fromList(utf8.encode('p')));
      expect(await disk.fileExists('/store/.cellar/format'), isTrue);
    });

    test('G4/G7: a folder with no mark runs rung 2 once on open, a store '
        'with the current mark runs none, and a read-only open writes no '
        'file', () async {
      final disk = VolatileFileSystem();
      await disk.createFolder('/store');
      await disk.createFolder('/store/.cellar');
      final before = disk.mutations;
      final reader = fileSystemBackendWithSeams('/store', os: disk);
      fileSystemSchemaRungLog.clear();
      await reader.exists('probe');
      await reader.dispose();

      expect(fileSystemSchemaRungLog, ['to:2']);
      expect(disk.mutations, before, reason: 'a read-only open writes nothing');
      expect(await disk.fileExists(_mark), isFalse);

      // The first write writes the current mark.
      final writer = fileSystemBackendWithSeams('/store', os: disk);
      await writer.write('k', _bytes(4));
      await writer.dispose();
      expect(await disk.fileExists(_mark), isTrue);
      expect(await _markOf(disk, _mark), {'v': 2, 'born': 1, 'minor': 0});

      // A later open finds the current mark and runs no rung.
      fileSystemSchemaRungLog.clear();
      final again = fileSystemBackendWithSeams('/store', os: disk);
      await again.exists('k');
      await again.dispose();
      expect(fileSystemSchemaRungLog, isEmpty);
    });

    test(
      'G7: a folder the first write creates gets mark 2 and runs no rung',
      () async {
        final disk = VolatileFileSystem();
        fileSystemSchemaRungLog.clear();
        final backend = fileSystemBackendWithSeams('/store', os: disk);
        await backend.write('k', _bytes(3));
        await backend.dispose();

        expect(fileSystemSchemaRungLog, isEmpty);
        expect(await disk.fileExists(_mark), isTrue);
        expect(await _markOf(disk, _mark), {'v': 2, 'born': 2, 'minor': 0});
      },
    );

    test('a 1.0.0 layout gets its format mark', () async {
      final disk = VolatileFileSystem();
      await disk.createFolder('/store');
      await disk.createFolder('/store/.cellar');
      await disk.writeFile('/store/Ab', _bytes(3));

      final backend = fileSystemBackendWithSeams('/store', os: disk);
      expect(await backend.exists('Ab'), isTrue);
      await backend.dispose();

      expect((await _markOf(disk, _mark))['v'], 2);
    });

    test('an absent mark reads as 1 and the next write writes it', () async {
      final disk = VolatileFileSystem();
      await disk.createFolder('/store');
      await disk.createFolder('/store/.cellar');
      final os = disk;
      expect(await readFileSystemFormatVersion(os, '/store/.cellar'), 1);

      final backend = fileSystemBackendWithSeams('/store', os: disk);
      await backend.write('k', _bytes(3));
      await backend.dispose();
      expect(await _markOf(disk, _mark), {'v': 2, 'born': 1, 'minor': 0});
      expect(
        await readFileSystemFormatVersion(os, '/store/.cellar'),
        fileSystemFormatVersion,
      );
    });

    test('a present mark that cannot be read throws CorruptedRecordError on '
        'every operation, and the store stays byte for byte', () async {
      final disk = VolatileFileSystem();
      await disk.createFolder('/store');
      await disk.createFolder('/store/.cellar');
      await disk.writeFile(_mark, Uint8List.fromList('{not json'.codeUnits));
      await disk.writeFile('/store/k', _bytes(3));
      final before = await _filesUnder(disk, '/store');

      await expectLater(
        readFileSystemFormatVersion(disk, '/store/.cellar'),
        throwsA(isA<CorruptedRecordError>()),
      );
      final backend = fileSystemBackendWithSeams('/store', os: disk);
      await expectLater(
        backend.write('k2', _bytes(3)),
        throwsA(isA<CorruptedRecordError>()),
      );
      await expectLater(
        backend.exists('k'),
        throwsA(isA<CorruptedRecordError>()),
      );
      await backend.dispose();

      expect(await _filesUnder(disk, '/store'), before);
    });

    test('a stale mark temp beside a valid mark is removed by the next open, '
        'and the mark is unchanged', () async {
      final disk = VolatileFileSystem();
      await disk.createFolder('/store');
      await disk.createFolder('/store/.cellar');
      await disk.writeFile(
        _mark,
        Uint8List.fromList(utf8.encode('{"v":2,"born":1}')),
      );
      // The temp's owner is gone: its owner file is there and no lock holds it.
      await disk.createFolder('/store/.cellar/owners');
      await disk.writeFile(
        '/store/.cellar/owners/0123456789abcdef',
        Uint8List(0),
      );
      const temp = '/store/.cellar/format.0123456789abcdef0011223344556677.tmp';
      await disk.writeFile(
        temp,
        Uint8List.fromList(utf8.encode('{"v":2,"born":2}')),
      );

      final backend = fileSystemBackendWithSeams('/store', os: disk);
      expect(await backend.exists('missing'), isFalse);
      await backend.dispose();

      expect(await disk.fileExists(temp), isFalse);
      expect(await _markOf(disk, _mark), {'v': 2, 'born': 1});
    });

    test('a mark temp written and never renamed leaves the old mark in force: '
        'the store opens at its old version', () async {
      final disk = VolatileFileSystem();
      await disk.createFolder('/store');
      await disk.createFolder('/store/.cellar');
      await disk.writeFile(_mark, Uint8List.fromList(utf8.encode('{"v":1}')));
      await disk.createFolder('/store/.cellar/owners');
      await disk.writeFile(
        '/store/.cellar/owners/fedcba9876543210',
        Uint8List(0),
      );
      const temp = '/store/.cellar/format.fedcba98765432100123456789abcdef.tmp';
      await disk.writeFile(
        temp,
        Uint8List.fromList(utf8.encode('{"v":2,"born":2}')),
      );

      final backend = fileSystemBackendWithSeams('/store', os: disk);
      expect(await backend.exists('missing'), isFalse);
      await backend.dispose();

      expect(await disk.fileExists(temp), isFalse);
      expect(await _markOf(disk, _mark), {'v': 1});
      expect(await readFileSystemFormatVersion(disk, '/store/.cellar'), 1);
    });

    test('a mark temp whose owner still holds its lock survives another '
        'instance\'s open', () async {
      final disk = VolatileFileSystem();
      await disk.createFolder('/store');
      final live = fileSystemBackendWithSeams(
        '/store',
        os: disk,
        ownerId: 'aaaaaaaaaaaaaaaa',
      );
      await live.write('k', _bytes(3));
      const temp = '/store/.cellar/format.aaaaaaaaaaaaaaaa1122334455667788.tmp';
      await disk.writeFile(temp, _bytes(4));

      final other = fileSystemBackendWithSeams(
        '/store',
        os: disk,
        ownerId: 'bbbbbbbbbbbbbbbb',
      );
      expect(await other.exists('k'), isTrue);
      await other.dispose();

      expect(await disk.fileExists(temp), isTrue);
      await live.dispose();
    });

    test('a mark temp whose owner file is present and unlocked is swept by the '
        'next open', () async {
      final disk = VolatileFileSystem();
      await disk.createFolder('/store');
      final first = fileSystemBackendWithSeams(
        '/store',
        os: disk,
        ownerId: 'cccccccccccccccc',
      );
      await first.write('k', _bytes(3));
      await first.dispose();
      // The crashed owner's file stays with no lock: what a crash leaves.
      await disk.writeFile(
        '/store/.cellar/owners/cccccccccccccccc',
        Uint8List(0),
      );
      const temp = '/store/.cellar/format.cccccccccccccccc1122334455667788.tmp';
      await disk.writeFile(temp, _bytes(4));

      final next = fileSystemBackendWithSeams(
        '/store',
        os: disk,
        ownerId: 'dddddddddddddddd',
      );
      expect(await next.exists('k'), isTrue);
      await next.dispose();

      expect(await disk.fileExists(temp), isFalse);
    });

    test('a mark that cannot be written fails the first write and writes no '
        'object, and absent keys still answer', () async {
      final disk = _RefusesFormatDisk();
      await disk.createFolder('/store');
      final backend = fileSystemBackendWithSeams('/store', os: disk);
      await expectLater(
        backend.write('k', _bytes(3)),
        throwsA(isA<WriteError>()),
      );
      expect(await disk.fileExists(_mark), isFalse);
      expect(await disk.fileExists('/store/k'), isFalse);
      expect(await backend.exists('k'), isFalse);
      await expectLater(backend.read('k'), throwsA(isA<ObjectNotFoundError>()));
      await backend.delete('k');
      await backend.dispose();
    });

    test('a first write whose object commit fails leaves a readable current '
        'mark and no object', () async {
      final disk = _RefusesObjectDisk();
      await disk.createFolder('/store');
      final backend = fileSystemBackendWithSeams('/store', os: disk);
      await expectLater(
        backend.write('k', _bytes(3)),
        throwsA(isA<WriteError>()),
      );
      expect(await _markOf(disk, _mark), {'v': 2, 'born': 1, 'minor': 0});
      expect(await disk.fileExists('/store/k'), isFalse);
      expect(await backend.exists('k'), isFalse);
      await backend.dispose();
    });

    test('a current mark without born is never rewritten, by a read or a '
        'write', () async {
      final disk = VolatileFileSystem();
      await disk.createFolder('/store');
      await disk.createFolder('/store/.cellar');
      await disk.writeFile(_mark, Uint8List.fromList(utf8.encode('{"v":2}')));
      final reader = fileSystemBackendWithSeams('/store', os: disk);
      await reader.exists('missing');
      await reader.dispose();
      expect(await _markOf(disk, _mark), {'v': 2});

      final writer = fileSystemBackendWithSeams('/store', os: disk);
      await writer.write('k', _bytes(3));
      await writer.dispose();
      expect(await _markOf(disk, _mark), {'v': 2});
    });

    test('a mark keeps its born and unknown fields on a rewrite', () async {
      final disk = VolatileFileSystem();
      await disk.createFolder('/store');
      await disk.createFolder('/store/.cellar');
      await disk.writeFile(
        _mark,
        Uint8List.fromList(
          utf8.encode(
            jsonEncode({'v': 1, 'born': 1, 'minor': 3, 'future': 'keep'}),
          ),
        ),
      );
      final writer = fileSystemBackendWithSeams('/store', os: disk);
      await writer.write('k', _bytes(3));
      await writer.dispose();
      expect(await _markOf(disk, _mark), {
        'v': 2,
        'born': 1,
        'minor': 3,
        'future': 'keep',
      });
    });

    for (final name in ['aA', 'con']) {
      test('an upgrade that renames $name keeps what the store was: born 1, '
          'and the minor and unknown fields of an older mark', () async {
        for (final (mark, expected) in [
          (null, {'v': 2, 'born': 1, 'minor': 0}),
          (
            {'v': 1, 'born': 1, 'minor': 3, 'future': 'keep'},
            {'v': 2, 'born': 1, 'minor': 3, 'future': 'keep'},
          ),
        ]) {
          final disk = VolatileFileSystem();
          await disk.createFolder('/store');
          if (mark != null) {
            await disk.createFolder('/store/.cellar');
            await disk.writeFile(
              _mark,
              Uint8List.fromList(utf8.encode(jsonEncode(mark))),
            );
          }
          await disk.writeFile('/store/$name', _bytes(3));

          final backend = fileSystemBackendWithSeams('/store', os: disk);
          expect(await backend.read(name), _bytes(3));
          await backend.dispose();

          expect(await disk.fileExists('/store/$name'), isFalse);
          expect(await _markOf(disk, _mark), expected);
        }
      });
    }

    test('an encrypted 1.0.0 object under a name the upgrade renames reads as '
        'plaintext', () async {
      final disk = VolatileFileSystem();
      await disk.createFolder('/store');
      final encryptor = FakeEncryptor();
      await disk.writeFile(
        '/store/aA',
        await encryptor.encryptBytes(_bytes(9), 'k'),
      );
      await disk.writeFile(
        '/store/aA.meta.json',
        Uint8List.fromList(
          utf8.encode(
            jsonEncode({
              'contentType': 'c/t',
              'metadata': {'encrypted': 'true', 'originalSize': '9'},
            }),
          ),
        ),
      );
      final inner = fileSystemBackendWithSeams('/store', os: disk);
      final layer = encryptedOver(
        inner,
        encryption: testEncryption(
          encryptorFormat: testEncryptorFormat(encryptor: encryptor, key: 'k'),
        ),
      );

      expect(await layer.read('aA'), _bytes(9));
      expect(await layer.readRange('aA', start: 0, length: 9), _bytes(9));
      final streamed = await layer.readStream('aA').toList();
      expect([for (final chunk in streamed) ...chunk], _bytes(9));
      final info = (await layer.head('aA'))!;
      expect(info.encrypted, isTrue);
      expect(info.size, 9);
      expect(
        jsonDecode(utf8.decode(await inner.read(encryptedStateKey))),
        containsPair('born', 1),
        reason: 'the layer keeps a mark and a birth of its own',
      );
      expect(await disk.fileExists('/store/aA'), isFalse);
      await layer.dispose();
      await inner.dispose();
    });

    test('a mark of a newer version refuses the store, changes nothing, and '
        'clearing the bucket still works', () async {
      final disk = VolatileFileSystem();
      await disk.createFolder('/store');
      await disk.createFolder('/store/.cellar');
      await disk.writeFile(_mark, Uint8List.fromList(utf8.encode('{"v":3}')));
      await disk.writeFile('/store/k', _bytes(3));

      final backend = fileSystemBackendWithSeams('/store', os: disk);
      final refused = throwsA(
        isA<IncompatibleStoreError>()
            .having((e) => e.found, 'found', 3)
            .having((e) => e.opensOldest, 'opensOldest', 1)
            .having((e) => e.opensNewest, 'opensNewest', 2),
      );
      await expectLater(backend.exists('k'), refused);
      await expectLater(backend.read('k'), refused);
      await expectLater(backend.write('k', _bytes(3)), refused);
      await expectLater(backend.listPage('', limit: 10), refused);

      // Nothing changed.
      expect(await _markOf(disk, _mark), {'v': 3});
      expect(await disk.readFile('/store/k'), _bytes(3));

      // clearBucket goes through the clearer capability and is refused too:
      // nothing is removed and the mark stays.
      await expectLater(backend.capabilities.clearer!.clear(), refused);
      expect(await disk.readFile('/store/k'), _bytes(3));
      expect(await _markOf(disk, _mark), {'v': 3});
      await backend.dispose();
    });

    test('a failed removal of cellar\'s own exclusion is named and retried '
        'by the next operation and open', () async {
      final disk = VolatileFileSystem();
      await disk.createFolder('/store');
      disk.backupRemovalFailure = FileSystemException(
        'removexattr refused',
        '/store',
      );
      final notices = <String>[];
      final first = fileSystemBackendWithSeams(
        '/store',
        os: disk,
        onNotice: (notice) => notices.add(notice.message),
      );
      await first.exists('probe');
      expect(notices, hasLength(1));
      expect(notices.single, contains('could not return the bucket at /store'));
      expect(notices.single, contains('removexattr refused'));
      expect(disk.backupRemovals, 1);
      expect(await disk.fileExists(_mark), isFalse);

      // The same instance retries and succeeds on its next operation.
      disk.backupRemovalFailure = null;
      await first.write('k', _bytes(3));
      expect(disk.backupRemovals, 2);
      expect(notices, hasLength(1));
      expect(await disk.fileExists(_mark), isTrue);
      await first.dispose();

      final second = fileSystemBackendWithSeams(
        '/store',
        os: disk,
        onNotice: (notice) => notices.add(notice.message),
      );
      await second.exists('k');
      expect(disk.backupRemovals, 3);
      expect(notices, hasLength(1));
      await second.dispose();
    });

    test(
      'a rung whose mark write fails is named, leaves the names renamed '
      'and the store unmarked, and the next open finishes and marks',
      () async {
        final disk = _RefusesFormatDisk();
        await disk.createFolder('/store');
        await disk.createFolder('/store/.cellar');
        await disk.writeFile('/store/Ab', _bytes(3));
        final notices = <String>[];
        final first = fileSystemBackendWithSeams(
          '/store',
          os: disk,
          onNotice: (notice) => notices.add(notice.message),
        );
        expect(await first.exists('Ab'), isTrue);
        await first.dispose();
        final markNotices = notices
            .where((n) => n.contains('could not write the format mark'))
            .toList();
        expect(markNotices, hasLength(1));
        expect(await disk.fileExists('/store/Ab'), isFalse);
        expect(await disk.fileExists(_mark), isFalse);

        disk.refuse = false;
        final second = fileSystemBackendWithSeams(
          '/store',
          os: disk,
          onNotice: (notice) => notices.add(notice.message),
        );
        await second.write('new', _bytes(3));
        expect(await disk.fileExists(_mark), isTrue);
        expect(await second.exists('Ab'), isTrue);
        expect(
          notices.where((n) => n.contains('could not write the format mark')),
          hasLength(1),
        );
        await second.dispose();
      },
    );
  });
}
