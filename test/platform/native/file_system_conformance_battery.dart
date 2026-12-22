/// The full StorageBackend contract over the REAL filesystem — the one
/// conformance run that needs a disk, so it lives in platform/native
/// instead of the runners — and again over the in-memory
/// VolatileFileSystem, which proves the FileSystemOs port carries every
/// operation the backend performs.
library;

import 'dart:io';

import 'package:cellar/backend.dart' show EncryptedBackend;
import 'package:cellar/src/backends/file_system/file_system_backend_native.dart';
import 'package:cellar/src/core/durability.dart';
import 'package:test/test.dart';

import '../../batteries/capability_law_battery.dart';
import '../../batteries/conformance_battery.dart';
import '../../batteries/jump_battery.dart';
import '../../harness/fake_encryptor.dart';
import '../../harness/temp_dir.dart';
import '../../harness/volatile_file_system.dart';

void registerFileSystemConformanceTests() {
  group('the contract over the filesystem', () {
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
    for (final level in Durability.values) {
      runStorageBackendConformance(
        'FileSystemBackend at $level',
        create: () => tracked(
          FileSystemBackend('${tempRoot.path}/${counter++}', durability: level),
        ),
        supportsMaterialize: true,
      );
    }

    runStorageBackendConformance(
      'FileSystemBackend over VolatileFileSystem',
      create: () => fileSystemBackendWithSeams(
        '/volatile/${counter++}',
        os: VolatileFileSystem(),
      ),
      supportsMaterialize: true,
    );

    // A volume with no file locks (a network share): the backend works as one
    // instance does, and no write fails because a lock is missing.
    runStorageBackendConformance(
      'FileSystemBackend over a disk without file locks',
      create: () => fileSystemBackendWithSeams(
        '/volatile/${counter++}',
        os: VolatileFileSystem()..lockSupported = false,
      ),
      supportsMaterialize: true,
    );

    // A disk that folds case, as the default macOS volume does: `aA` and `aa`
    // are one file there, so the store must keep the keys apart by their names.
    runStorageBackendConformance(
      'FileSystemBackend over a disk that folds case',
      create: () => fileSystemBackendWithSeams(
        '/volatile/${counter++}',
        os: VolatileFileSystem(foldsCase: true),
      ),
      supportsMaterialize: true,
    );

    // The stack a filesystem bucket is built into: the encryption layer over
    // the files.
    runStorageBackendConformance(
      'EncryptedBackend over FileSystemBackend',
      create: () => EncryptedBackend(
        inner: fileSystemBackendWithSeams(
          '/volatile/${counter++}',
          os: VolatileFileSystem(),
        ),
        encryptor: FakeEncryptor(),
        keyResolver: const FixedKeyResolver('conformance-key'),
      ),
    );

    // What each filesystem stack declares, and what a scope does without it.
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
    );
    late FileSystemBackend encryptedFiles;
    runCapabilityLaw(
      'EncryptedBackend over FileSystemBackend',
      () {
        encryptedFiles = fileSystemBackendWithSeams(
          '/volatile/${counter++}',
          os: VolatileFileSystem(),
        );
        return EncryptedBackend(
          inner: encryptedFiles,
          encryptor: FakeEncryptor(),
          keyResolver: const FixedKeyResolver('conformance-key'),
        );
      },
      closeInner: () => encryptedFiles.dispose(),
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
    );

    // The jump battery over each filesystem stack: a real folder, then the
    // chunk and encryption layers over the volatile disk.
    runJumpBattery(
      'FileSystemBackend',
      () => FileSystemBackend('${tempRoot.path}/jump${counter++}'),
    );
    late FileSystemBackend jumpEncryptedFiles;
    runJumpBattery('EncryptedBackend over FileSystemBackend', () {
      jumpEncryptedFiles = fileSystemBackendWithSeams(
        '/volatile/jump${counter++}',
        os: VolatileFileSystem(),
      );
      return EncryptedBackend(
        inner: jumpEncryptedFiles,
        encryptor: FakeEncryptor(),
        keyResolver: const FixedKeyResolver('conformance-key'),
      );
    }, closeInner: () => jumpEncryptedFiles.dispose());
  });
}
