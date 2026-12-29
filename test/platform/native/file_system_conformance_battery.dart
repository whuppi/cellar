/// The full StorageBackend contract over the REAL filesystem — the one
/// conformance run that needs a disk, so it lives in platform/native
/// instead of the runners — and again over the in-memory
/// VolatileFileSystem, which proves the FileSystemOs port carries every
/// operation the backend performs.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:cellar/backend.dart' show PreconditionFailedError, WriteOptions;
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:cellar/src/backends/file_system/os/shared/dart_io/call_limit.dart';
import 'package:cellar/src/contract/durability.dart';
import 'package:test/test.dart';

import '../../batteries/capability_law_battery.dart';
import '../../batteries/conformance_battery.dart';
import '../../batteries/jump_battery.dart';
import '../../harness/damageable_store.dart';
import '../../harness/host_port.dart';
import '../../harness/test_encryption.dart';
import '../../harness/temp_dir.dart';
import '../../harness/volatile_file_system.dart';

/// A base folder on the volatile disk, in the style of the run.
String _volatileBase(bool windowsStyle, String name) =>
    windowsStyle ? r'C:\Users\x\store\' + name : '/volatile/$name';

/// Makes the file at [path] one the system does not let this account read, and
/// proves it: on Windows by an entry that denies Everyone the file's data, and
/// elsewhere by its mode. A privilege can pass an entry by, so the refusal is
/// tried, never taken for granted.
Future<void> _takeFromReaders(String path) async {
  final (command, arguments) = Platform.isWindows
      ? ('icacls', [path.replaceAll('/', r'\'), '/deny', '*S-1-1-0:(RD)'])
      : ('chmod', ['000', path]);
  final done = await Process.run(command, arguments);
  expect(done.exitCode, 0, reason: '${done.stdout}${done.stderr}');
  await expectLater(
    File(path).readAsBytes(),
    throwsA(isA<FileSystemException>()),
    reason: 'this account reads a file that is closed to it',
  );
}

/// A metadata file whose content is damaged is no damaged object: the object
/// reads whole as one without metadata, and every call goes on. It needs no
/// permission, so it runs on every system's real disk.
void registerFileSystemDamagedContentTests() {
  final damages = <String, List<int> Function(List<int> bytes)>{
    'cut in the middle': (bytes) => bytes.sublist(0, bytes.length ~/ 2),
    'empty': (_) => const [],
    'random bytes': (_) => const [0xff, 0x00, 0x13, 0x37, 0xc3, 0x28],
  };
  for (final MapEntry(key: name, value: damage) in damages.entries) {
    group('a metadata file with damaged content, $name', () {
      late String root;
      late FileSystemBackend store;

      Future<void> damageOf(String key) async {
        final file = File('$root/$key.meta.json');
        await file.writeAsBytes(damage(await file.readAsBytes()));
      }

      setUp(() async {
        final folder = await makeTempDir('damaged_content_');
        addTearDown(() => folder.delete(recursive: true));
        root = folder.path;
        store = FileSystemBackend(root);
        addTearDown(store.dispose);
        for (final key in ['a', 'b', 'c']) {
          await store.write(
            key,
            _bytes('old-$key'),
            const WriteOptions(contentType: 'c/t', metadata: {'m': '1'}),
          );
        }
        await damageOf('b');
      });

      test('the object reads whole, without its metadata', () async {
        final head = (await store.head('b'))!;
        expect(head.size, 5);
        expect(head.metadata, isEmpty);
        expect(head.contentType, isNull);
        expect(await store.read('b'), _bytes('old-b'));
        final entries = (await store.listPage(
          '',
          limit: 9,
          withInfo: true,
        )).entries;
        expect(entries.map((entry) => entry.key), ['a', 'b', 'c']);
        expect(entries[1].info, head);
        expect(entries[2].info!.metadata, {'m': '1'});
      });

      test('a delete, a write, a copy and a move onto it, and one from it, all '
          'go on', () async {
        await expectLater(
          store.write('b', _bytes('x'), const WriteOptions(ifAbsent: true)),
          throwsA(isA<PreconditionFailedError>()),
        );
        await store.copy('b', 'copied');
        expect(await store.read('copied'), _bytes('old-b'));
        await store.write('b', _bytes('fresh'));
        expect(await store.read('b'), _bytes('fresh'));

        final move = store.capabilities.mover!.move;
        await damageOf('b');
        await move('a', 'b');
        expect((await store.head('b'))!.metadata, {'m': '1'});
        await damageOf('b');
        await move('b', 'moved');
        expect(await store.read('moved'), _bytes('old-a'));

        await damageOf('c');
        await store.delete('c');
        expect(await store.exists('c'), isFalse);
        expect(File('$root/c.meta.json').existsSync(), isFalse);
      });
    });
  }
}

Uint8List _bytes(String text) => Uint8List.fromList(text.codeUnits);

/// Registers the contract over the filesystem. With [windowsStyle] the volatile
/// disks answer as Windows does, at a base `C:\Users\x\store`; the runs on this
/// machine's real disk are skipped, since the real disk is not that style.
void registerFileSystemConformanceTests({bool windowsStyle = false}) {
  final style = windowsStyle ? 'Windows style' : 'POSIX style';
  group('the contract over the filesystem, $style', () {
    late Directory tempRoot;
    var counter = 0;
    setUpAll(() async => tempRoot = await makeTempDir('conformance_fs_'));
    tearDownAll(() => deleteTempDir(tempRoot));

    FileSystemBackend tracked(FileSystemBackend backend) {
      addTearDown(backend.dispose);
      return backend;
    }

    // Once per level: each runs its own flush calls against the real disk,
    // which on this OS is the FFI path of `FileSystemOs.flush`.
    if (!windowsStyle) {
      for (final level in Durability.values) {
        runStorageBackendConformance(
          'FileSystemBackend at $level',
          create: (_) {
            final root = '${tempRoot.path}/${counter++}';
            return tracked(
              damageable(
                FileSystemBackend(root, durability: level),
                (key) => _takeFromReaders('$root/$key.meta.json'),
              ),
            );
          },
          supportsMaterialize: true,
        );
      }
    }

    // Both ends of the limit on long file calls: one place, where a call that
    // held it and waited for another would never end, and more places than
    // `dart:io` has threads.
    if (!windowsStyle) {
      for (final places in [1, 64]) {
        runStorageBackendConformance(
          'FileSystemBackend with $places long calls at a time',
          create: (_) {
            final root = '${tempRoot.path}/${counter++}';
            return tracked(
              damageable(
                fileSystemBackendWithSeams(
                  root,
                  os: hostPortWith(CallLimit(places)),
                ),
                (key) => _takeFromReaders('$root/$key.meta.json'),
              ),
            );
          },
          supportsMaterialize: true,
        );
      }
    }

    for (final level in Durability.values) {
      runStorageBackendConformance(
        'FileSystemBackend over VolatileFileSystem at $level',
        create: (_) => _volatileStack(
          _volatileBase(windowsStyle, '${counter++}'),
          VolatileFileSystem(windowsStyle: windowsStyle),
          durability: level,
        ),
        supportsMaterialize: true,
      );
    }

    runStorageBackendConformance(
      'FileSystemBackend over VolatileFileSystem',
      create: (_) => _volatileStack(
        _volatileBase(windowsStyle, '${counter++}'),
        VolatileFileSystem(windowsStyle: windowsStyle),
      ),
      supportsMaterialize: true,
    );

    // A volume with no file locks (a network share): the backend works as one
    // instance does, and no write fails because a lock is missing.
    runStorageBackendConformance(
      'FileSystemBackend over a disk without file locks',
      create: (_) => _volatileStack(
        _volatileBase(windowsStyle, '${counter++}'),
        VolatileFileSystem(windowsStyle: windowsStyle)..lockSupported = false,
      ),
      supportsMaterialize: true,
    );

    // A disk that folds case, as the default macOS volume does: `aA` and `aa`
    // are one file there, so the store must keep the keys apart by their names.
    runStorageBackendConformance(
      'FileSystemBackend over a disk that folds case',
      create: (_) => _volatileStack(
        _volatileBase(windowsStyle, '${counter++}'),
        VolatileFileSystem(foldsCase: true, windowsStyle: windowsStyle),
      ),
      supportsMaterialize: true,
    );

    // The stack a filesystem bucket is built into: the encryption layer over
    // the files.
    runStorageBackendConformance(
      'EncryptedBackend over FileSystemBackend',
      create: (bucket) => damageableEncrypted(
        _volatileStack(
          _volatileBase(windowsStyle, '${counter++}'),
          VolatileFileSystem(windowsStyle: windowsStyle),
        ),
        bucket: bucket,
      ),
    );

    // What each filesystem stack declares, and what a scope does without it.
    if (!windowsStyle) {
      runCapabilityLaw(
        'FileSystemBackend',
        () => FileSystemBackend('${tempRoot.path}/${counter++}'),
        offers: {
          'volumes',
          'mover',
          'storedBytes',
          'conditions',
          'verifier',
          'materializer',
          'persistence',
          'ageStamps',
          'clearer',
        },
        windowsPaths: Platform.isWindows,
      );
    }
    late FileSystemBackend encryptedFiles;
    runCapabilityLaw(
      'EncryptedBackend over FileSystemBackend',
      () {
        encryptedFiles = fileSystemBackendWithSeams(
          _volatileBase(windowsStyle, '${counter++}'),
          os: VolatileFileSystem(windowsStyle: windowsStyle),
        );
        return encryptedOver(encryptedFiles);
      },
      closeInner: () => encryptedFiles.dispose(),
      windowsPaths: windowsStyle,
      offers: {
        'volumes',
        'mover',
        'storedBytes',
        'conditions',
        'encryption',
        'verifier',
        'materializer',
        'persistence',
        'ageStamps',
        'clearer',
      },
    );

    // The jump battery over each filesystem stack: a real folder, then the
    // chunk and encryption layers over the volatile disk.
    if (!windowsStyle) {
      runJumpBattery(
        'FileSystemBackend',
        () => FileSystemBackend('${tempRoot.path}/jump${counter++}'),
      );
    }
    late FileSystemBackend jumpEncryptedFiles;
    runJumpBattery('EncryptedBackend over FileSystemBackend', () {
      jumpEncryptedFiles = fileSystemBackendWithSeams(
        _volatileBase(windowsStyle, 'jump${counter++}'),
        os: VolatileFileSystem(windowsStyle: windowsStyle),
      );
      return encryptedOver(jumpEncryptedFiles);
    }, closeInner: () => jumpEncryptedFiles.dispose());
  });
}

/// A store on [disk], whose objects a test damages by taking the metadata file
/// away from its reader.
FileSystemBackend _volatileStack(
  String root,
  VolatileFileSystem disk, {
  Durability durability = Durability.relaxed,
}) => damageable(
  fileSystemBackendWithSeams(root, os: disk, durability: durability),
  (key) async => disk.makeUnreadable('$root/$key.meta.json'),
);
