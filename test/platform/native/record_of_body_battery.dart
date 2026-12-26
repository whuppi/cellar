/// Which objects of the file system the encryption layer judges by their
/// record and which by their bytes, what that costs, and what a restore that
/// loses file times changes. The stores of 1.0.0 are the ones the released
/// package made (test/fixtures/cut_1_0_0).
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart';
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart'
    show fileSystemBackendWithSeams;
import 'package:cellar/src/decorators/chunked_upgrade/chunked_backend_upgrade.dart'
    show chunkedBackendUpgradeDrained;
import 'package:cellar/src/rules/reserved_metadata.dart' show metaSeal;
import 'package:test/test.dart';

import '../../../tool/compat/api_2/encryptor.dart';
import '../../harness/test_encryption.dart';
import '../../harness/committed_chunked_store.dart';
import '../../harness/header_reads.dart';
import '../../harness/real_time.dart';
import '../../harness/temp_dir.dart';
import '../../harness/timeouts.dart';
import '../../harness/transferred_objects.dart';
import '../../harness/volatile_file_system.dart';

Uint8List _bytes(String text) => Uint8List.fromList(utf8.encode(text));

const _encryptor = TestObjectEncryptorV2();
final _secret = _bytes('the secret text');

/// The layer of this build over [store], which reads what 1.0.0 encrypted
/// through its own encryptor, and the plain objects 1.0.0 kept beside them.
EncryptedBackend _over(StorageBackend store) => encryptedOver(
  store,
  bucket: 'main',
  encryption: testEncryption(
    encryptorFormat: testEncryptorFormat(encryptor: _encryptor, key: 'key'),
  ),
);

/// Copies the folder [from] to [to], which it makes, with new file times.
void _copyFolder(String from, String to) {
  Directory(to).createSync(recursive: true);
  for (final entry in Directory(from).listSync()) {
    final name = entry.uri.pathSegments.lastWhere((s) => s.isNotEmpty);
    if (entry is Directory) {
      _copyFolder(entry.path, '$to/$name');
    } else {
      File('$to/$name').writeAsBytesSync((entry as File).readAsBytesSync());
    }
  }
}

/// The stores of transferred objects on the filesystem and through the chunk
/// layer of 1.0.0.
void registerTransferredFileTests() {
  Future<String> laid(String state) async {
    final base = await makeTempDir('cellar_transferred_');
    addTearDown(() => base.delete(recursive: true));
    _copyFolder('test/fixtures/cut_1_0_0/$state', '${base.path}/other');
    return '${base.path}/other';
  }

  Future<Uint8List> bytesOf(MaterializedObject handle) =>
      File((handle as MaterializedFile).path).readAsBytes();

  for (final state in ['transferDefaultOff', 'transferNoLayer']) {
    runTransferredObjects(
      'the filesystem, $state',
      () async {
        final backend = FileSystemBackend(await laid(state));
        addTearDown(backend.dispose);
        return (backend: backend, bytesOf: bytesOf, drain: null);
      },
      twice: state == 'transferNoLayer',
      readsOfReal: 1,
    );
  }
  for (final drained in [false, true]) {
    runTransferredObjects('the chunk layer over the filesystem'
        '${drained ? ', drained at the start' : ''}', () async {
      final folder = FileSystemBackend(await laid('transferChunked'));
      addTearDown(folder.dispose);
      final upgrade = ChunkedBackendUpgrade(oldStore: folder, current: folder);
      addTearDown(upgrade.dispose);
      Future<void> drain() async {
        await upgrade.listPage('', limit: 1);
        await chunkedBackendUpgradeDrained(upgrade);
      }

      if (drained) await drain();
      return (backend: upgrade, bytesOf: bytesOf, drain: drain);
    }, twice: false);
  }
}

void registerRecordOfBodyTests() {
  late String base;

  setUp(() async {
    final folder = await makeTempDir('cellar_record_');
    addTearDown(() => folder.delete(recursive: true));
    base = folder.path;
  });

  /// The bucket folder of a fresh copy of the 1.0.0 store [state].
  String laid(String state) {
    final folder = '$base/$state';
    _copyFolder('test/fixtures/cut_1_0_0/$state', folder);
    return folder;
  }

  Future<({Cellar cellar, HeaderReads reads, List<String> notices})> opened(
    StorageBackend Function(void Function(StorageNotice notice) onNotice) make,
  ) async {
    final notices = <String>[];
    final reads = HeaderReads(
      make((notice) => notices.add(notice.message)),
      _encryptor.headerSize,
    );
    final layer = _over(reads);
    final cellar = Cellar.withBackends({'main': layer}, defaultBucket: 'main');
    await cellar.open();
    addTearDown(layer.dispose);
    addTearDown(cellar.dispose);
    addTearDown(reads.inner.dispose);
    reads.count = 0;
    return (cellar: cellar, reads: reads, notices: notices);
  }

  Future<({Cellar cellar, HeaderReads reads, List<String> notices})> openedAt(
    String folder,
  ) => opened((notice) => FileSystemBackend(folder, onNotice: notice));

  List<String> stale(List<String> notices) => [
    for (final notice in notices)
      if (notice.contains('earlier object')) notice,
  ];

  group('a record 1.0.0 left with another body', () {
    test('new ciphertext under the old plain record is told once', () async {
      final at = await openedAt(laid('stale'));

      expect(await at.cellar.read('secret'), _secret);
      final info = (await at.cellar.head('secret'))!;
      await at.cellar.list('');

      // The old record's content type stays: 1.0.0 stored no other.
      expect(info.contentType, 'a/b');
      expect(stale(at.notices), hasLength(1));
      expect(stale(at.notices).single, contains('"secret"'));
    });

    test('a plain body under the old encrypted record shows none of its '
        'names, and is told once', () async {
      final at = await openedAt(laid('rev'));

      expect(await at.cellar.read('secret'), _bytes('plain now'));
      expect((await at.cellar.head('secret'))!.metadata, isEmpty);
      expect((await at.cellar.list('')).single.metadata, isEmpty);
      expect(stale(at.notices), hasLength(1));
    });

    test('a body with no metadata file is no earlier object\'s', () async {
      final at = await openedAt(laid('write-kill'));

      expect(await at.cellar.read('secret'), _secret);
      await at.cellar.head('secret');

      expect(stale(at.notices), isEmpty);
    });

    for (final state in ['write-kill', 'stale']) {
      test('a move writes the truth and takes the time of the move, and a move '
          'of the sealed object keeps it ($state)', () async {
        final folder = laid(state);
        File('$folder/secret').setLastModifiedSync(DateTime.utc(2020));
        final at = await openedAt(folder);
        final before = (await at.cellar.head('secret'))!;
        await at.cellar.move('secret', 'moved');

        at.reads.count = 0;
        final info = (await at.cellar.head('moved'))!;
        expect(at.reads.count, 0);
        expect(info.encrypted, isTrue);
        expect(info.size, _secret.length);
        // The move sealed what 1.0.0 encrypted, so its bytes are new ones.
        expect(before.lastModified, DateTime.utc(2020));
        expect(info.lastModified.isAfter(before.lastModified), isTrue);
        expect(await at.cellar.read('moved'), _secret);
        final record = jsonDecode(
          File('$folder/moved.meta.json').readAsStringSync(),
        ) as Map<String, Object?>;
        expect((record['metadata']! as Map).keys, [metaSeal]);

        // A sealed object is moved by its store, which keeps its time.
        await at.cellar.move('moved', 'again');
        final again = (await at.cellar.head('again'))!;
        expect(again.lastModified, info.lastModified);
        expect(again.encrypted, isTrue);
        expect(await at.cellar.read('again'), _secret);
      });

      test('a metadata change settles the object ($state)', () async {
        final folder = laid(state);
        final stored = File('$folder/secret').readAsBytesSync();
        final at = await openedAt(folder);
        await at.cellar.replaceMetadata('secret', metadata: {'m': '1'});

        at.reads.count = 0;
        final info = (await at.cellar.head('secret'))!;

        expect(at.reads.count, 0);
        expect(info.encrypted, isTrue);
        expect(info.size, _secret.length);
        expect(info.metadata, {'m': '1'});
        expect(await at.cellar.read('secret'), _secret);
        final record = jsonDecode(
          File('$folder/secret.meta.json').readAsStringSync(),
        ) as Map<String, Object?>;
        expect(record['v'], 1);
        expect(record['metadata'], {
          'm': '1',
          'cellar.encrypted': 'true',
          'cellar.originalSize': '15',
        });
        expect(File('$folder/secret').readAsBytesSync(), stored);
      });
    }

    test("a plain object copied over an encrypted one by 1.0.0, which left the "
        "old object's metadata file", () async {
      // No write was cut: an ordinary copy of 1.0.0 makes this record.
      final at = await openedAt(laid('copiedOver'));
      for (final (key, length, reads) in [
        ('longer', 300, 1),
        ('shorter', 9, 0),
        ('equal', 15, 0),
      ]) {
        final content = Uint8List.fromList(List.filled(length, 0x70));
        at.reads.count = 0;
        final info = (await at.cellar.head(key))!;
        // Longer than the named plaintext proves nothing here, so one look.
        expect(at.reads.count, reads, reason: key);
        expect(info.encrypted, isFalse, reason: key);
        expect(info.size, length, reason: key);
        expect(info.metadata, isEmpty, reason: key);
        expect(await at.cellar.read(key), content, reason: key);
        final streamed = BytesBuilder();
        await at.cellar.readStream(key).forEach(streamed.add);
        expect(streamed.takeBytes(), content, reason: key);
        expect(
          await at.cellar.readRange(key, start: 2, length: 5),
          content.sublist(2, 7),
          reason: key,
        );
        await at.cellar.move(key, 'moved_$key');
        expect(await at.cellar.read('moved_$key'), content, reason: key);
        expect((await at.cellar.head('moved_$key'))!.encrypted, isFalse);
      }
      expect(stale(at.notices), hasLength(1));
    });

    test('an encrypted object whose metadata file had too long a name for '
        '1.0.0 to write', () async {
      // 1.0.0's write threw, after it had stored the body (make_states.sh prints
      // it). The bytes are those of another object: a file of this name cannot
      // be checked out on every system.
      final key = 'n' * 250;
      final folder = laid('write-kill');
      try {
        File('$folder/secret').renameSync('$folder/$key');
      } on FileSystemException {
        markTestSkipped('this system has no file name of 250 characters');
        return;
      }
      final at = await openedAt(folder);

      expect(await at.cellar.read(key), _secret);
      final info = (await at.cellar.head(key))!;
      expect(info.encrypted, isTrue);
      expect(info.size, _secret.length);
    });

    test('an old size is never used: new ciphertext under the record of an '
        'older encrypted object', () async {
      // What a kill leaves of an encrypted write over an encrypted object.
      final folder = laid('write-kill');
      File('$folder/secret.meta.json').writeAsStringSync(
        '{"contentType":null,'
        '"metadata":{"encrypted":"true","originalSize":"3"}}',
      );
      final at = await openedAt(folder);

      expect((await at.cellar.head('secret'))!.size, _secret.length);
      expect((await at.cellar.list('')).single.size, _secret.length);
      await at.cellar.move('secret', 'moved');
      expect((await at.cellar.head('moved'))!.size, _secret.length);
      expect(await at.cellar.read('moved'), _secret);
    });
  });

  group('whole objects of 1.0.0', () {
    const encrypted = {
      'enc',
      'enc_meta',
      'enc_stream',
      'empty',
      'empty_stream',
    };
    Uint8List content(String key) => key.startsWith('empty')
        ? Uint8List(0)
        : key.startsWith('enc')
        ? _secret
        : _bytes('plain bytes');
    const keys = [...encrypted, 'plain', 'plain_meta'];

    Future<void> expectWhole(Cellar cellar, String key, {String? as}) async {
      final at = as ?? key;
      expect(await cellar.read(at), content(key), reason: at);
      final streamed = BytesBuilder();
      await cellar.readStream(at).forEach(streamed.add);
      expect(streamed.takeBytes(), content(key), reason: at);
      final info = (await cellar.head(at))!;
      expect(info.encrypted, encrypted.contains(key), reason: at);
      expect(info.size, content(key).length, reason: at);
      final typed = key.endsWith('_meta');
      expect(info.contentType, typed ? 'a/b' : null, reason: at);
      expect(info.metadata, typed ? {'m': '1'} : isEmpty, reason: at);
    }

    test('read, copy and move as before, with no notice', () async {
      final at = await openedAt(laid('whole'));
      for (final key in keys) {
        await expectWhole(at.cellar, key);
        await at.cellar.copy(key, 'copy_$key');
        await expectWhole(at.cellar, key, as: 'copy_$key');
        await at.cellar.move(key, 'move_$key');
        await expectWhole(at.cellar, key, as: 'move_$key');
        expect(await at.cellar.exists(key), isFalse);
      }
      expect(stale(at.notices), isEmpty);
    });

    test('head and a listing cost one header read for each, until it is '
        'written', () async {
      final at = await openedAt(laid('whole'));
      for (final key in keys) {
        at.reads.count = 0;
        await at.cellar.head(key);
        // A body shorter than a header is plain without a look.
        expect(at.reads.count, encrypted.contains(key) ? 1 : 0, reason: key);
      }
      at.reads.count = 0;
      await at.cellar.list('');
      expect(at.reads.count, encrypted.length);

      await at.cellar.write('enc', _secret);
      at.reads.count = 0;
      await at.cellar.head('enc');
      expect(at.reads.count, 0);
    });

    test('an empty object that is a header and nothing more is empty while a '
        'record names it so', () async {
      final folder = laid('headerAlone');
      final at = await openedAt(folder);
      for (final key in ['empty', 'empty_stream']) {
        expect(await at.cellar.read(key), isEmpty);
        expect(await at.cellar.readStream(key).toList(), isEmpty);
        expect((await at.cellar.head(key))!.size, 0);
        expect((await at.cellar.head(key))!.encrypted, isTrue);
      }

      // A metadata change writes the names anew, and the object stays empty.
      await at.cellar.replaceMetadata('empty', contentType: 'c/d');
      expect(await at.cellar.read('empty'), isEmpty);
      expect((await at.cellar.head('empty'))!.size, 0);
      expect((await at.cellar.head('empty'))!.encrypted, isTrue);

      File('$folder/empty.meta.json').deleteSync();
      File('$folder/empty_stream.meta.json').writeAsStringSync('{"conte');
      final corrupt = throwsA(isA<CorruptedObjectError>());
      for (final key in ['empty', 'empty_stream']) {
        await expectLater(at.cellar.read(key), corrupt);
        await expectLater(at.cellar.readStream(key).toList(), corrupt);
        await expectLater(at.cellar.head(key), corrupt);
      }
    });

    for (final state in ['emptyStream', 'emptyStreamHeaderAlone']) {
      test('a streamed write of no bytes that ended before its size was stored '
          'is empty ($state)', () async {
        // 1.0.0 stored the ciphertext with the name `encrypted` alone, then the
        // metadata again with the size.
        final folder = laid(state);
        final at = await openedAt(folder);

        expect(await at.cellar.read('secret'), isEmpty);
        expect(await at.cellar.readStream('secret').toList(), isEmpty);
        expect(
          await at.cellar.readRange('secret', start: 0, length: 4),
          isEmpty,
        );
        final info = (await at.cellar.head('secret'))!;
        expect(info.encrypted, isTrue);
        expect(info.size, 0);
        expect((await at.cellar.list('')).single.size, 0);
        await at.cellar.move('secret', 'moved');
        expect(await at.cellar.read('moved'), isEmpty);
        expect((await at.cellar.head('moved'))!.size, 0);
        expect(stale(at.notices), isEmpty);
      });
    }

    test('a header and nothing more under a record that names other bytes is '
        'damage', () async {
      final folder = laid('emptyStreamHeaderAlone');
      File('$folder/secret.meta.json').writeAsStringSync(
        '{"contentType":null,'
        '"metadata":{"encrypted":"true","originalSize":"15"}}',
      );
      final at = await openedAt(folder);
      final corrupt = throwsA(isA<CorruptedObjectError>());

      await expectLater(at.cellar.read('secret'), corrupt);
      await expectLater(at.cellar.readStream('secret').toList(), corrupt);
      await expectLater(at.cellar.head('secret'), corrupt);
    });

    test('many objects that 1.0.0 stored plain tell nothing, and many under an '
        'earlier record tell once', () async {
      final folder = laid('transferDefaultOff');
      // Its record names the size it had before the application added to it.
      File('$folder/grown').deleteSync();
      File('$folder/grown.meta.json').deleteSync();
      final record = File('$folder/copied.meta.json').readAsStringSync();
      for (var i = 0; i < 300; i++) {
        File('$folder/k$i').writeAsBytesSync(_secret);
        File('$folder/k$i.meta.json').writeAsStringSync(record);
      }
      final at = await openedAt(folder);
      await at.cellar.list('');
      expect(stale(at.notices), isEmpty);

      for (var i = 0; i < 300; i++) {
        File('$folder/k$i').writeAsBytesSync(_bytes('plain now'));
      }
      await at.cellar.list('');
      await at.cellar.read('k1');
      expect(stale(at.notices), hasLength(1));
    });

    test('an encrypted object that 1.0.0 writes into a store of this build is '
        'decrypted', () async {
      final at = await openedAt(laid('later'));
      for (final (key, content) in [
        ('new', _bytes('of this build')),
        ('secret', _secret),
      ]) {
        expect(await at.cellar.read(key), content);
        expect((await at.cellar.head(key))!.encrypted, isTrue);
        expect((await at.cellar.head(key))!.size, content.length);
        expect((await at.cellar.head(key))!.metadata, isEmpty);
      }
      await at.cellar.move('secret', 'moved');
      expect(await at.cellar.read('moved'), _secret);
      expect((await at.cellar.head('moved'))!.encrypted, isTrue);
    });
  });

  test('the old objects of a chunk store cost no header read', () async {
    final folder = await committedBucket('chunkedEncrypted', 303);
    final store = FileSystemBackend(folder);
    addTearDown(store.dispose);
    final upgrade = ChunkedBackendUpgrade(oldStore: store, current: store);
    addTearDown(upgrade.dispose);
    final reads = HeaderReads(upgrade, _encryptor.headerSize);
    final layer = _over(reads);
    Future<int> headsAndList() async {
      final page = await layer.listPage('', limit: 1000, withInfo: true);
      var encrypted = 0;
      for (final entry in page.entries) {
        final info = await layer.head(entry.key);
        if (info?.encrypted ?? false) encrypted++;
      }
      return encrypted;
    }

    expect(await headsAndList(), greaterThan(0));
    await chunkedBackendUpgradeDrained(upgrade);
    expect(await headsAndList(), greaterThan(0));
    expect(reads.count, 0);
  }, timeout: t(60));

  group('without encryption, over a store with a mark', () {
    test('a body of 1.0.0 with no metadata file is handed out as it is '
        'stored', () async {
      final folder = laid('write-kill');
      await (await openedAt(folder)).cellar.dispose();
      final cellar = Cellar.withBackends({
        'main': FileSystemBackend(folder),
      }, defaultBucket: 'main');
      await cellar.open();
      addTearDown(cellar.dispose);

      // No encryptor, so nothing here can tell: the README names the case.
      expect(
        await cellar.read('secret'),
        File('$folder/secret').readAsBytesSync(),
      );
    });

    test('a whole record of 1.0.0 that says encrypted is refused', () async {
      final folder = laid('whole');
      await (await openedAt(folder)).cellar.dispose();
      final cellar = Cellar.withBackends({
        'main': FileSystemBackend(folder),
      }, defaultBucket: 'main');
      await cellar.open();
      addTearDown(cellar.dispose);

      await expectLater(
        cellar.read('enc'),
        throwsA(isA<EncryptionKeyMissingError>()),
      );
      expect(await cellar.read('plain'), _bytes('plain bytes'));
    });
  });

  group('a lifecycle pass over a store of 1.0.0', () {
    // What a head says of each object, and its stored bytes: 247 in all.
    const truth = {
      'enc': (true, 15),
      'enc_meta': (true, 15),
      'enc_stream': (true, 15),
      'empty': (true, 0),
      'empty_stream': (true, 0),
      'plain': (false, 11),
      'plain_meta': (false, 11),
    };

    test('walks with no header read, and its callbacks hear what each object '
        'is', () async {
      final folder = laid('whole');
      final raw = FileSystemBackend(folder);
      addTearDown(raw.dispose);
      final reads = HeaderReads(raw, _encryptor.headerSize);
      final asked = <String, (bool, int)>{};
      final evicted = <String, (bool, int)>{};
      var evict = false;

      Future<void> passWith(int maxBytes, {bool asks = true}) async {
        final cellar = Cellar.withBackends(
          {'main': reads},
          defaultBucket: 'main',
          encryption: testEncryption(
            encryptorFormat: testEncryptorFormat(
              encryptor: _encryptor,
              key: 'key',
            ),
          ),
          encryptionModes: const {'main': EncryptionMode.byDefault},
          lifecycles: {
            'main': Lifecycle(
              maxBytes: maxBytes,
              canEvict: asks
                  ? (eviction) {
                      asked[eviction.entry.key] = (
                        eviction.entry.info!.encrypted,
                        eviction.entry.info!.size,
                      );
                      return evict;
                    }
                  : null,
              onEvicted: (eviction) => evicted[eviction.entry.key] = (
                eviction.entry.info!.encrypted,
                eviction.entry.info!.size,
              ),
            ),
          },
        );
        await cellar.open();
        reads.count = 0;
        await cellar.runLifecycle();
        await cellar.dispose();
      }

      await passWith(1000, asks: false);
      expect(evicted, isEmpty);
      expect(reads.count, 0);

      await passWith(100);
      expect(asked, truth);
      expect(evicted, isEmpty);

      evict = true;
      await passWith(100);
      expect(evicted, isNotEmpty);
      for (final MapEntry(:key, :value) in evicted.entries) {
        expect(value, truth[key], reason: key);
        expect(await raw.exists(key), isFalse, reason: key);
      }
      expect(evicted.length, lessThan(truth.length));
    });

    test('that evicts reads one header for each encrypted object it evicts, '
        'and none for a plain one', () async {
      final raw = FileSystemBackend(laid('whole'));
      addTearDown(raw.dispose);
      final reads = HeaderReads(raw, _encryptor.headerSize);
      final evicted = <String>[];
      final cellar = Cellar.withBackends(
        {'main': reads},
        defaultBucket: 'main',
        encryption: testEncryption(
          encryptorFormat: testEncryptorFormat(
            encryptor: _encryptor,
            key: 'key',
          ),
        ),
        encryptionModes: const {'main': EncryptionMode.byDefault},
        lifecycles: {
          'main': Lifecycle(
            maxBytes: 1,
            onEvicted: (eviction) => evicted.add(eviction.entry.key),
          ),
        },
      );
      await cellar.open();
      await cellar.runLifecycle();
      await cellar.dispose();

      expect(evicted, unorderedEquals(truth.keys));
      final encrypted = truth.values.where((of) => of.$1);
      expect(reads.count, encrypted.length);
    });
  });

  group('a store of this build whose file times were lost', () {
    /// `enc` encrypted, `like` a plain object that begins like a ciphertext, and
    /// `cut` an encrypted object whose bytes are then replaced by as many that
    /// do not open.
    Future<Uint8List> seed(StorageBackend raw) async {
      final layer = _over(raw);
      final like = await _encryptor.encryptBytes(_bytes('not ours'), 'other');
      await layer.write('enc', _secret);
      await layer.write('enc_stream', _secret);
      await layer.write('like', like, const WriteOptions(encrypt: false));
      await layer.write('cut', _secret);
      return like;
    }

    Future<void> expectAsBefore(
      ({Cellar cellar, HeaderReads reads, List<String> notices}) at,
      Uint8List like,
    ) async {
      for (final key in ['enc', 'enc_stream', 'like', 'cut']) {
        await at.cellar.head(key);
      }
      await at.cellar.list('');
      expect(at.reads.count, 0);
      expect(await at.cellar.read('enc'), _secret);
      expect(await at.cellar.read('enc_stream'), _secret);
      expect((await at.cellar.head('enc'))!.encrypted, isTrue);
      expect(await at.cellar.read('like'), like);
      expect((await at.cellar.head('like'))!.encrypted, isFalse);
      await expectLater(
        at.cellar.read('cut'),
        throwsA(isA<ChunkVerificationError>()),
      );
      expect(stale(at.notices), isEmpty);
    }

    test('is judged by its records (a disk that changes every time)', () async {
      final disk = VolatileFileSystem();
      const root = '/store';
      final first = fileSystemBackendWithSeams(root, os: disk);
      final like = await seed(first);
      await first.dispose();
      final size = (await disk.statFile('$root/cut'))!.size;
      await disk.writeFile('$root/cut', Uint8List(size));
      await for (final entry in disk.listFolder(root, recursive: true)) {
        if (entry.isFile) {
          await disk.setModified(entry.path, DateTime.utc(2031, 1, 1));
        }
      }

      await expectAsBefore(
        await opened(
          (notice) =>
              fileSystemBackendWithSeams(root, os: disk, onNotice: notice),
        ),
        like,
      );
    });

    test('is judged by its records (a real copy)', () async {
      final first = FileSystemBackend('$base/first');
      final like = await seed(first);
      await first.dispose();
      final cut = File('$base/first/cut');
      cut.writeAsBytesSync(Uint8List(cut.lengthSync()));
      _copyFolder('$base/first', '$base/restored');

      await expectAsBefore(await openedAt('$base/restored'), like);
    });

    for (final restored in [false, true]) {
      test('a ciphertext cut below its header is damage, never a plain object '
          '(${restored ? 'restored' : 'in place'})', () async {
        final first = FileSystemBackend('$base/first');
        await seed(first);
        await first.dispose();
        final cut = File('$base/first/enc');
        cut.writeAsBytesSync(cut.readAsBytesSync().sublist(0, 9));
        if (restored) _copyFolder('$base/first', '$base/restored');

        final at = await openedAt('$base/${restored ? 'restored' : 'first'}');
        final corrupt = throwsA(isA<CorruptedObjectError>());
        await expectLater(at.cellar.read('enc'), corrupt);
        await expectLater(at.cellar.readStream('enc').toList(), corrupt);
        await expectLater(
          at.cellar.readRange('enc', start: 0, length: 4),
          corrupt,
        );
        // Its record names 15 bytes, which the 9 stored ones have no room for.
        await expectLater(at.cellar.head('enc'), corrupt);
      });
    }

    test('a record over another body of exactly the same stored size is '
        'believed', () async {
      // What the rule gives up: a size that is equal tells nothing, and the
      // time cannot be asked, since a restore changes it. An interrupted write
      // of an earlier build over an object of this one is caught by its size,
      // unless it stores exactly as many bytes.
      final raw = FileSystemBackend('$base/first');
      final cipher = await _encryptor.encryptBytes(_secret, 'key');
      await raw.write('k', Uint8List(cipher.length));
      await raw.dispose();
      final file = File('$base/first/k');
      file.writeAsBytesSync(cipher);

      final at = await openedAt('$base/first');
      expect(await at.cellar.read('k'), cipher);
      expect((await at.cellar.head('k'))!.encrypted, isFalse);

      file.writeAsBytesSync(await _encryptor.encryptBytes(_bytes('x'), 'key'));
      expect(await at.cellar.read('k'), _bytes('x'));
    });

    test('a copy of a damaged object is damaged too', () async {
      final first = FileSystemBackend('$base/first', checksum: true);
      await first.write('k', _secret);
      await first.write('whole', _secret);
      await first.dispose();
      final file = File('$base/first/k');
      file.writeAsBytesSync(file.readAsBytesSync()..[0] ^= 1);
      _copyFolder('$base/first', '$base/restored');

      final restored = FileSystemBackend('$base/restored', checksum: true);
      addTearDown(restored.dispose);
      await restored.copy('k', 'copy');
      await restored.copy('whole', 'whole_copy');
      final verifier = restored.capabilities.verifier!;
      final damaged = throwsA(isA<CorruptedObjectError>());
      await expectLater(verifier.verify('k'), damaged);
      await expectLater(verifier.verify('copy'), damaged);
      expect(await verifier.verify('whole_copy'), VerifyOutcome.verified);
    });

    test('has new etags, and keeps its ages, checksums and metadata', () async {
      final first = FileSystemBackend('$base/first', checksum: true);
      await first.write(
        'k',
        _secret,
        WriteOptions(metadata: const {'m': '1'}, agedFrom: DateTime.utc(2020)),
      );
      final before = (await first.head('k'))!;
      await first.dispose();
      await clockMovesOn(
        const Duration(milliseconds: 25),
        so: 'the files of the copy get a later time',
      );
      _copyFolder('$base/first', '$base/restored');

      final restored = FileSystemBackend('$base/restored', checksum: true);
      addTearDown(restored.dispose);
      final after = (await restored.head('k'))!;
      expect(before.etag, startsWith('r'));
      expect(after.etag, isNot(before.etag));
      expect(after.etag, isNot(startsWith('r')));
      expect(after.metadata, {'m': '1'});
      expect(after.agedFrom, DateTime.utc(2020));
      expect(after.lastModified, isNot(before.lastModified));

      // An etag kept from before no longer holds; the one it has now does.
      await expectLater(
        restored.write('k', _secret, WriteOptions(ifMatch: before.etag)),
        throwsA(isA<PreconditionFailedError>()),
      );
      expect(
        await restored.capabilities.verifier!.verify('k'),
        VerifyOutcome.verified,
      );
      final file = File('$base/restored/k');
      final damaged = file.readAsBytesSync()..[0] ^= 1;
      file.writeAsBytesSync(damaged);
      await expectLater(
        restored.capabilities.verifier!.verify('k'),
        throwsA(isA<CorruptedObjectError>()),
      );
      file.writeAsBytesSync(_secret);
      await restored.write(
        'k',
        _secret,
        WriteOptions(ifMatch: (await restored.head('k'))!.etag),
      );
      expect((await restored.head('k'))!.etag, startsWith('r'));
    });
  });
}
