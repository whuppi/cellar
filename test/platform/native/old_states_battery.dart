// vm-only: opens the states a 1.0.0 store can be left in that a seeded run of
// ops does not reach (tool/compat/runner/bin/states.dart.in). The files of each
// state are what the release's real code left; `make test-cross-version` makes
// them again and compares.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart';
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart'
    show fileSystemBackendWithSeams;
import 'package:test/test.dart';

import '../../../tool/compat/api_2/encryptor.dart';
import '../../../tool/compat/core/test_encryptor.dart' show testEncryptionKey;
import '../../../tool/compat/native/old_states.dart';
import '../../harness/in_memory_backend.dart';
import '../../harness/test_encryption.dart';
import '../../harness/volatile_file_system.dart';

Future<String> _text(Future<Uint8List> read) async => utf8.decode(await read);

/// A cellar over one file-system bucket at [folder].
Future<Cellar> _open(
  String folder, {
  String? keyPrefix,
  Lifecycle? lifecycle,
  void Function(StorageNotice notice)? onNotice,
}) async {
  final backend = FileSystemBackend(folder, onNotice: onNotice);
  final cellar = Cellar.withBackends(
    {'default': backend},
    defaultBucket: 'default',
    keyPrefix: keyPrefix,
    lifecycles: {if (lifecycle != null) 'default': lifecycle},
  );
  addTearDown(() async {
    await cellar.dispose();
    await backend.dispose();
  });
  await cellar.open();
  return cellar;
}

/// A store with no room: nothing moves into it, so an upgrade over it answers
/// from the old layout.
final class _FullStore extends ForwardingBackend {
  _FullStore(super.inner);

  @override
  Future<void> writeStream(
    String key,
    Stream<List<int>> byteStream, [
    WriteOptions options = const WriteOptions(),
  ]) async => throw StorageFullError(key, cause: 'full');

  @override
  Future<void> write(
    String key,
    Uint8List bytes, [
    WriteOptions options = const WriteOptions(),
  ]) async => throw StorageFullError(key, cause: 'full');
}

void registerOldStatesTests() {
  final states = readOldStates();

  /// A folder with the files of the state [name].
  Future<String> planted(String name) async {
    final folder = Directory.systemTemp.createTempSync('old_state_$name');
    addTearDown(() => folder.deleteSync(recursive: true));
    plantOldState(states[name]!, folder.path);
    return folder.path;
  }

  group('a store 1.0.0 left with two prefixes in one bucket', () {
    test('an open with clearOnOpen and one prefix leaves the other', () async {
      final folder = await planted('twoPrefixes');

      final cleared = await _open(
        folder,
        keyPrefix: 'tmp',
        lifecycle: const Lifecycle(clearOnOpen: true),
      );

      expect(await cleared.listKeys(''), isEmpty);
      final whole = await _open(folder);
      expect(await whole.listKeys(''), ['user/a/doc']);
      expect(await _text(whole.read('user/a/doc')), 'of a');
    });
  });

  group('a store 1.0.0 left with objects under the names of cellar\'s own '
      'files', () {
    // Each key, and the text 1.0.0 wrote.
    const readable = {
      'U/Big.meta.json': 'hello Big',
      'U/Meta.meta.json': 'hello Meta',
      'V/Up.cellar_write.Y': 'hello Up',
      'c': 'hello c',
      'c.meta.json/x': 'hello cx',
      'd.meta.json/x': 'hello d',
      'f.meta.json': 'hello f',
      'f/y': 'hello fy',
      'm/a.meta.json': 'hello a',
      'm/b': 'body b',
      'm/m.meta.json': 'hello m',
      'm/p.meta.json': '{"contentType":null,"metadata":{}}',
      'w/x.cellar_write.y': 'hello w',
      'w/z.cellar_tombstone.1': 'hello t',
    };

    test('every one is listed, counted and read by its key, at the first open '
        'and at the next', () async {
      final folder = await planted('reservedNames');
      for (var opened = 0; opened < 2; opened++) {
        final cellar = await _open(folder);
        expect(
          await cellar.listKeys(''),
          unorderedEquals(readable.keys),
          reason: 'open $opened',
        );
        expect(
          await cellar.storedBytes(),
          readable.values.fold(0, (sum, text) => sum + text.length),
        );
        for (final MapEntry(:key, value: text) in readable.entries) {
          expect(await _text(cellar.read(key)), text, reason: key);
          expect(await cellar.exists(key), isTrue, reason: key);
          expect((await cellar.head(key))!.size, text.length, reason: key);
          expect(
            await _text(cellar.readRange(key, start: 1, length: 3)),
            text.substring(1, 4),
            reason: key,
          );
          expect(
            utf8.decode([
              await for (final piece in cellar.readStream(key)) ...piece,
            ]),
            text,
            reason: key,
          );
        }
        expect((await cellar.head('m/m.meta.json'))!.contentType, 'text/m');
        for (final key in [
          'm/m.meta.json',
          'm/p.meta.json',
          'U/Meta.meta.json',
        ]) {
          expect((await cellar.head(key))!.metadata, {'k': 'v'}, reason: key);
        }
        expect(await cellar.listKeys('m/a.meta'), ['m/a.meta.json']);
        final handle = await cellar.materialize('m/a.meta.json');
        expect(
          File((handle as MaterializedFile).path).readAsStringSync(),
          'hello a',
        );
        await handle.dispose();
      }
    });

    test(
      'each one is copied, moved and deleted, and none is created',
      () async {
        final folder = await planted('reservedNames');
        final cellar = await _open(folder);
        var left = readable.length;
        for (final MapEntry(:key, value: text) in readable.entries) {
          if (key == 'c' || key == 'f/y' || key == 'm/b') continue;
          await cellar.copy(key, 'copies/one');
          expect(await _text(cellar.read('copies/one')), text, reason: key);
          await cellar.delete('copies/one');
          final info = await cellar.head(key);
          await cellar.move(key, 'moved/one');
          expect(await _text(cellar.read('moved/one')), text, reason: key);
          expect((await cellar.head('moved/one'))!.metadata, info!.metadata);
          expect(await cellar.exists(key), isFalse, reason: key);
          await expectLater(
            cellar.move('moved/one', key),
            throwsA(isA<InvalidKeyError>()),
            reason: key,
          );
          await expectLater(
            () => cellar.write(key, Uint8List(1)),
            throwsA(isA<InvalidKeyError>()),
            reason: key,
          );
          await cellar.delete('moved/one');
          left--;
          expect(await cellar.listKeys(''), hasLength(left), reason: key);
        }

        final again = await _open(await planted('reservedNames'));
        for (final key in readable.keys) {
          await again.delete(key);
          expect(await again.exists(key), isFalse, reason: key);
        }
        expect(await again.listKeys(''), isEmpty);
      },
    );

    test('a prefix delete reaches them by their keys', () async {
      final cellar = await _open(await planted('reservedNames'));
      await cellar.deletePrefix('m/a.meta');
      await cellar.deletePrefix('w/x.cellar');
      await cellar.deletePrefix('d.meta.json/');
      expect(
        await cellar.listKeys(''),
        unorderedEquals(
          readable.keys.toSet().difference({
            'm/a.meta.json',
            'w/x.cellar_write.y',
            'd.meta.json/x',
          }),
        ),
      );
    });

    test('the name beside an object is that object\'s metadata, refused on '
        'every call', () async {
      final cellar = await _open(await planted('reservedNames'));
      final refused = throwsA(
        isA<InvalidKeyError>()
            .having((e) => e.key, 'key', 'm/b.meta.json')
            .having((e) => e.message, 'message', contains('object "m/b"')),
      );
      const key = 'm/b.meta.json';
      await expectLater(() => cellar.read(key), refused);
      await expectLater(cellar.readStream(key).drain<void>(), refused);
      await expectLater(
        () => cellar.readRange(key, start: 0, length: 1),
        refused,
      );
      await expectLater(() => cellar.head(key), refused);
      await expectLater(() => cellar.exists(key), refused);
      await expectLater(() => cellar.delete(key), refused);
      await expectLater(() => cellar.copy(key, 'x'), refused);
      await expectLater(() => cellar.move(key, 'x'), refused);
      await expectLater(() => cellar.materialize(key), refused);
      await expectLater(() => cellar.replaceMetadata(key), refused);
      expect(await _text(cellar.read('m/b')), 'body b');
    });

    test('a write that needs the name for its metadata is a key conflict, and '
        'the older object stays until it is deleted', () async {
      final cellar = await _open(await planted('reservedNames'));
      for (final (key, older) in [
        ('m/a', 'm/a.meta.json'),
        ('U/Big', 'U/Big.meta.json'),
        ('d', 'd.meta.json/x'),
      ]) {
        final conflict = throwsA(
          isA<KeyConflictError>()
              .having((e) => e.key, 'key', key)
              .having((e) => e.conflictsWith, 'conflictsWith', older),
        );
        await expectLater(
          cellar.write(key, Uint8List(1), metadata: {'k': 'v'}),
          conflict,
        );
        await expectLater(cellar.writeStream(key, Stream.value([1])), conflict);
        await expectLater(cellar.copy('m/b', key), conflict);
        await expectLater(cellar.move('m/b', key), conflict);
        await expectLater(cellar.move(older, key), conflict);
        expect(await cellar.exists(key), isFalse);
        expect(await _text(cellar.read(older)), readable[older]);

        await cellar.delete(older);
        await cellar.write(key, Uint8List(1), metadata: {'k': 'v'});
        expect((await cellar.head(key))!.metadata, {'k': 'v'});
      }
    });

    test(
      'one whose name no key gives does not block a write for good',
      () async {
        final folder = await planted('reservedNames');
        File('$folder/v1..meta.json').writeAsStringSync('hello v1');
        final cellar = await _open(folder);
        expect(await cellar.exists('v1..meta.json'), isFalse);
        await cellar.write('v1.', Uint8List(1), metadata: {'k': 'v'});
        expect((await cellar.head('v1.'))!.metadata, {'k': 'v'});
      },
    );

    test('the one whose content is what cellar writes in its own file is '
        'removed at the first open, which says so once', () async {
      final folder = await planted('reservedNames');
      final notices = <String>[];
      for (var opened = 0; opened < 2; opened++) {
        final cellar = await _open(
          folder,
          onNotice: (notice) => notices.add(notice.message),
        );
        expect(await cellar.exists('m/o.meta.json'), isFalse);
        expect(File('$folder/m/o.meta.json').existsSync(), isFalse);
      }
      const said =
          'cellar: removed 1 metadata files that an earlier build left with no '
          'object beside them';
      expect(notices.where((notice) => notice.contains('metadata')), [said]);
    });
  });

  group('a chunk store 1.0.0 left', () {
    /// The upgrade of the state's chunk store into a store of its own, after
    /// its drain.
    Future<(ChunkedBackendUpgrade, FileSystemBackend)> drained([
      String? at,
    ]) async {
      final folder = at ?? await planted('chunkNames');
      final old = FileSystemBackend(folder);
      final current = FileSystemBackend('${folder}_new');
      addTearDown(() => Directory('${folder}_new').deleteSync(recursive: true));
      final upgrade = ChunkedBackendUpgrade(oldStore: old, current: current);
      addTearDown(() async {
        await upgrade.dispose();
        await old.dispose();
        await current.dispose();
      });
      await upgrade.capabilities.leftovers!.sweep();
      return (upgrade, current);
    }

    test('an object whose own metadata uses a name of the chunk layer has the '
        'bytes 1.0.0 answered, before the drain and after it', () async {
      final said = states['chunkNames']!.answers! as Map<String, Object?>;
      final old = FileSystemBackend(await planted('chunkNames'));
      addTearDown(old.dispose);
      final before = ChunkedBackendUpgrade(
        oldStore: old,
        current: _FullStore(InMemoryBackend()),
      );
      addTearDown(before.dispose);
      final (after, _) = await drained();
      for (final MapEntry(:key, value: answer) in said.entries) {
        if (key == 'list' || key == 'ranges') continue;
        final {'read': text, 'size': size} = answer! as Map<String, Object?>;
        final ranges =
            ((said['ranges']! as Map<String, Object?>)[key]!
                    as Map<String, Object?>)
                .cast<String, String>();
        // Before the move the size is the one 1.0.0 gave.
        expect((await before.head(key))!.size, size, reason: key);
        for (final upgrade in [before, after]) {
          expect(await upgrade.exists(key), isTrue, reason: key);
          for (final MapEntry(key: range, value: old) in ranges.entries) {
            if (text == 'CorruptedFileError') continue;
            final [start, length] = range.split('+').map(int.parse).toList();
            final given = await _text(
              upgrade.readRange(key, start: start, length: length),
            );
            // A count of the caller's: the range 1.0.0 gave. A size of the
            // caller's: what the chunks hold, so never less than 1.0.0 gave.
            if (key.startsWith('count')) {
              expect(given, old, reason: '$key $range');
            } else {
              final whole = text! as String;
              expect(
                given,
                start >= whole.length
                    ? ''
                    : whole.substring(
                        start,
                        (start + length).clamp(0, whole.length),
                      ),
                reason: '$key $range',
              );
              if (old != 'CorruptedFileError') expect(given, startsWith(old));
            }
          }
          if (text == 'CorruptedFileError') {
            await expectLater(
              upgrade.read(key),
              throwsA(isA<CorruptedObjectError>()),
              reason: key,
            );
            continue;
          }
          expect(await _text(upgrade.read(key)), text, reason: key);
          expect(
            utf8.decode([
              await for (final piece in upgrade.readStream(key)) ...piece,
            ]),
            text,
            reason: key,
          );
        }
        final info = (await after.head(key))!;
        expect(info.metadata, {
          if ({'plain', 'sizeText', 'k.meta.json'}.contains(key))
            'owner': 'ada',
        }, reason: key);
        if (text is String &&
            text != 'CorruptedFileError' &&
            !key.startsWith('count')) {
          expect(info.size, text.length, reason: key);
        }
      }
    });

    test('an object whose own metadata replaced the count of its chunks is not '
        'moved, and keeps every chunk until it is written anew', () async {
      final folder = await planted('chunkNames');
      final (upgrade, current) = await drained(folder);
      final old = FileSystemBackend(folder);
      addTearDown(old.dispose);
      Future<List<String>> chunksOf(String key) async => [
        await for (final entry in old.walk('${key}__g'))
          await _text(old.read(entry.key)),
      ];
      for (final (key, read) in [('countText', ''), ('countLess', '0123')]) {
        final chunks = unorderedEquals(['0123', '4567', '89']);
        expect(await _text(upgrade.read(key)), read, reason: key);
        expect(await current.exists(key), isFalse, reason: key);
        expect(await chunksOf(key), chunks, reason: key);
        await expectLater(
          upgrade.replaceMetadata(key, metadata: {'m': '1'}),
          throwsA(isA<CorruptedObjectError>()),
          reason: key,
        );
        expect(await chunksOf(key), chunks, reason: key);

        // What the guide says makes it whole.
        final info = (await upgrade.head(key))!;
        final all = await upgrade.readRange(key, start: 0, length: info.size);
        await upgrade.write(key, all, WriteOptions(metadata: info.metadata));
        expect(await _text(current.read(key)), '0123456789');
        expect((await upgrade.head(key))!.size, 10);
        expect(await chunksOf(key), isEmpty, reason: key);
      }
    });

    test('an object whose key the current store may not create stays readable '
        'in the old layout, and the drain goes on past it', () async {
      final (upgrade, current) = await drained();
      expect(await _text(upgrade.read('k.meta.json')), '0123456789');
      expect(await current.exists('k.meta.json'), isFalse);
      expect(await _text(current.read('plain')), '0123456789');
      expect(await _text(current.read('sizeEqual')), '0123456789');
      await upgrade.delete('k.meta.json');
      expect(await upgrade.exists('k.meta.json'), isFalse);
    });
  });

  test('a decrypted temp 1.0.0 left with no metadata is no object: the first '
      'open removes it', () async {
    final folder = await planted('decryptedTemp');
    bool isTemp(FileSystemEntity entry) => entry.path.contains('__decrypted');
    final files = Directory(folder);
    expect(files.listSync(recursive: true).where(isTemp), hasLength(1));

    final inner = FileSystemBackend(folder);
    final backend = encryptedOver(
      inner,
      encryption: testEncryption(
        encryptorFormat: testEncryptorFormat(
          encryptor: const TestObjectEncryptorV2(),
          key: testEncryptionKey,
        ),
      ),
    );
    addTearDown(() async {
      await backend.dispose();
      await inner.dispose();
    });

    expect(
      [await for (final entry in backend.walk('')) entry.key],
      ['d/secret'],
    );
    expect(await _text(backend.read('d/secret')), 'the plain text');
    expect(files.listSync(recursive: true).where(isTemp), isEmpty);
  });

  test('the objects of a 1.0.0 cellar whose keyPrefix had an empty part or a '
      'dot first are found as the migration guide says', () async {
    final folder = await planted('prefixForms');
    Future<List<String>> keysUnder(String prefix) async =>
        (await _open(folder, keyPrefix: prefix)).listKeys('');

    // The guide's step for a dot, before the first open.
    Directory('$folder/.dot').renameSync('$folder/dot');

    expect(await keysUnder('plain'), ['doc']);
    expect(await keysUnder('a b'), ['doc']);
    // 1.0.0's path had no empty part, and 2.0.0 looks for one.
    expect(await keysUnder('slash/'), isEmpty);
    expect(await keysUnder('slash'), ['doc']);
    expect(await keysUnder('two//parts'), isEmpty);
    expect(await keysUnder('two/parts'), ['doc']);
    expect(await keysUnder('.dot'), isEmpty);
    expect(await keysUnder('dot'), ['doc']);
  });

  group('the temps of the streamed writes 1.0.0 was cut in', () {
    String rootOf(VolatileFileSystem disk) =>
        disk.olderWriteDeletedFirst ? 'D:/store' : '/store';

    /// The state on a disk of its own, POSIX or Windows style, opened twice.
    Future<(VolatileFileSystem, List<String>, StorageBackend)> opened({
      required bool windows,
    }) async {
      final disk = VolatileFileSystem(windowsStyle: windows);
      final root = rootOf(disk);
      await disk.createFolder('$root/d');
      for (final MapEntry(key: path, value: text)
          in states['writeTemp']!.files.entries) {
        await disk.writeFile('$root/$path', utf8.encode(text));
      }
      final notices = <String>[];
      late StorageBackend backend;
      for (var opened = 0; opened < 2; opened++) {
        notices.clear();
        backend = fileSystemBackendWithSeams(
          root,
          os: disk,
          onNotice: (notice) => notices.add(notice.message),
        );
        addTearDown(backend.dispose);
        expect(
          [await for (final entry in backend.walk('')) entry.key],
          ['d/kept'],
        );
        expect(await _text(backend.read('d/kept')), 'whole');
        if (opened == 0) await backend.dispose();
      }
      return (disk, notices, backend);
    }

    Future<List<String>> tempsOn(VolatileFileSystem disk) async => [
      await for (final entry in disk.listFolder(
        '${rootOf(disk)}/d',
        recursive: false,
      ))
        if (entry.path.contains('.cellar_write.')) entry.path,
    ];

    test('are removed at the open where a rename replaces a file: the object '
        'of each is whole or absent', () async {
      final (disk, notices, _) = await opened(windows: false);
      expect(await tempsOn(disk), isEmpty);
      expect(notices.where((notice) => notice.contains('only copy')), isEmpty);
    });

    test('on Windows, the one whose object is not beside it stays and is told '
        'of, since 1.0.0 deleted the object first', () async {
      final (disk, notices, backend) = await opened(windows: true);
      expect(await tempsOn(disk), [contains('/d/fresh.cellar_write.')]);
      expect(
        notices.where((notice) => notice.contains('only copy')).single,
        contains('written for the key "d/fresh"'),
      );

      // An object at the key proves it a leftover.
      await backend.write('d/fresh', utf8.encode('anew'));
      await backend.capabilities.leftovers!.sweep();
      expect(await tempsOn(disk), isEmpty);
      expect(await _text(backend.read('d/fresh')), 'anew');
    });

    test(
      'a caller\'s object with the marker and another ending stays',
      () async {
        for (final windows in [false, true]) {
          final (disk, _, backend) = await opened(windows: windows);
          await disk.writeFile(
            '${rootOf(disk)}/d/x.cellar_write.12',
            utf8.encode('of the caller'),
          );
          await backend.capabilities.leftovers!.sweep();
          expect(
            await _text(backend.read('d/x.cellar_write.12')),
            'of the caller',
          );
        }
      },
    );
  });
}
