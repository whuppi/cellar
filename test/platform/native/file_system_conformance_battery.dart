/// The full StorageBackend contract over the REAL filesystem — the one
/// conformance run that needs a disk, so it lives in platform/native
/// instead of the runners — and again over the in-memory
/// VolatileFileSystem, which proves the FileSystemOs port carries every
/// operation the backend performs.
library;

import 'dart:io';

import 'package:cellar/backend.dart' show EncryptedBackend;
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:cellar/src/contract/durability.dart';
import 'package:test/test.dart';

import '../../batteries/capability_law_battery.dart';
import '../../batteries/conformance_battery.dart';
import '../../batteries/jump_battery.dart';
import '../../harness/damageable_store.dart';
import '../../harness/fake_encryptor.dart';
import '../../harness/temp_dir.dart';
import '../../harness/volatile_file_system.dart';

/// A base folder on the volatile disk, in the style of the run.
String _volatileBase(bool windowsStyle, String name) =>
    windowsStyle ? r'C:\Users\x\store\' + name : '/volatile/$name';

/// Registers the contract over the filesystem. With [windowsStyle] the volatile
/// disks answer as Windows does, at a base `C:\Users\x\store`; the runs on this
/// machine's real disk are skipped, since the real disk is not that style.
void registerFileSystemConformanceTests({bool windowsStyle = false}) {
  final style = windowsStyle ? 'Windows style' : 'POSIX style';
  group('the contract over the filesystem, $style', () {
    late Directory tempRoot;
    var counter = 0;
    setUpAll(() async => tempRoot = await makeTempDir('conformance_fs_'));
    tearDownAll(() async {
      try {
        await tempRoot.delete(recursive: true);
      } on FileSystemException {
        // A failed delete is ignored: a leaked temp dir is the OS's problem, not
        // a test failure.
      }
    });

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
          create: () {
            final root = '${tempRoot.path}/${counter++}';
            return tracked(
              damageable(
                FileSystemBackend(root, durability: level),
                (key) async => expect(
                  Process.runSync('chmod', [
                    '000',
                    '$root/$key.meta.json',
                  ]).exitCode,
                  0,
                ),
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
        create: () => _volatileStack(
          _volatileBase(windowsStyle, '${counter++}'),
          VolatileFileSystem(windowsStyle: windowsStyle),
          durability: level,
        ),
        supportsMaterialize: true,
      );
    }

    runStorageBackendConformance(
      'FileSystemBackend over VolatileFileSystem',
      create: () => _volatileStack(
        _volatileBase(windowsStyle, '${counter++}'),
        VolatileFileSystem(windowsStyle: windowsStyle),
      ),
      supportsMaterialize: true,
    );

    // A volume with no file locks (a network share): the backend works as one
    // instance does, and no write fails because a lock is missing.
    runStorageBackendConformance(
      'FileSystemBackend over a disk without file locks',
      create: () => _volatileStack(
        _volatileBase(windowsStyle, '${counter++}'),
        VolatileFileSystem(windowsStyle: windowsStyle)..lockSupported = false,
      ),
      supportsMaterialize: true,
    );

    // A disk that folds case, as the default macOS volume does: `aA` and `aa`
    // are one file there, so the store must keep the keys apart by their names.
    runStorageBackendConformance(
      'FileSystemBackend over a disk that folds case',
      create: () => _volatileStack(
        _volatileBase(windowsStyle, '${counter++}'),
        VolatileFileSystem(foldsCase: true, windowsStyle: windowsStyle),
      ),
      supportsMaterialize: true,
    );

    // The stack a filesystem bucket is built into: the encryption layer over
    // the files.
    runStorageBackendConformance(
      'EncryptedBackend over FileSystemBackend',
      create: () => damageableEncrypted(
        _volatileStack(
          _volatileBase(windowsStyle, '${counter++}'),
          VolatileFileSystem(windowsStyle: windowsStyle),
        ),
        'conformance-key',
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
        return EncryptedBackend(
          inner: encryptedFiles,
          encryptor: FakeEncryptor(),
          keyResolver: const FixedKeyResolver('conformance-key'),
        );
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
      return EncryptedBackend(
        inner: jumpEncryptedFiles,
        encryptor: FakeEncryptor(),
        keyResolver: const FixedKeyResolver('conformance-key'),
      );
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
