/// The full StorageBackend contract over the REAL filesystem — the one
/// conformance run that needs a disk, so it lives in platform/native
/// instead of the runners — and again over the in-memory
/// VolatileFileSystem, which proves the FileSystemOs port carries every
/// operation the backend performs.
library;

import 'dart:io';

import 'package:cellar/cellar_lowlevel.dart'
    show ChunkedBackend, EncryptedBackend;
import 'package:cellar/src/backends/file_system/file_system_backend_native.dart';
import 'package:cellar/src/core/durability.dart';
import 'package:test/test.dart';

import '../../batteries/capability_law_battery.dart';
import '../../batteries/conformance_battery.dart';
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
        // Best-effort cleanup; a leaked temp dir is the OS's problem, not
        // a test failure.
      }
    });

    // Once per level: each runs its own flush calls against the real disk,
    // which on this OS is the FFI path of `FileSystemOs.flush`.
    for (final level in Durability.values) {
      runStorageBackendConformance(
        'FileSystemBackend at $level',
        create: () => FileSystemBackend(
          '${tempRoot.path}/${counter++}',
          durability: level,
        ),
        supportsMaterialize: true,
      );
    }

    runStorageBackendConformance(
      'FileSystemBackend over VolatileFileSystem',
      create: () =>
          FileSystemBackend('/volatile/${counter++}', os: VolatileFileSystem()),
      supportsMaterialize: true,
    );

    // A volume with no file locks (a network share): the backend works as one
    // instance does, and no write fails because a lock is missing.
    runStorageBackendConformance(
      'FileSystemBackend over a disk without file locks',
      create: () => FileSystemBackend(
        '/volatile/${counter++}',
        os: VolatileFileSystem()..lockSupported = false,
      ),
      supportsMaterialize: true,
    );

    // The stacks a filesystem bucket is built into: records of the chunk layer
    // in files, and the encryption layer over the files.
    runStorageBackendConformance(
      'ChunkedBackend over FileSystemBackend',
      create: () => ChunkedBackend(
        backing: FileSystemBackend(
          '/volatile/${counter++}',
          os: VolatileFileSystem(),
        ),
      ),
    );
    runStorageBackendConformance(
      'EncryptedBackend over FileSystemBackend',
      create: () => EncryptedBackend(
        inner: FileSystemBackend(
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
        'move',
        'storedBytes',
        'conditions',
        'verifier',
        'materializer',
      },
    );
    late FileSystemBackend chunkedFiles;
    runCapabilityLaw(
      'ChunkedBackend over FileSystemBackend',
      () {
        chunkedFiles = FileSystemBackend(
          '/volatile/${counter++}',
          os: VolatileFileSystem(),
        );
        return ChunkedBackend(backing: chunkedFiles);
      },
      closeInner: () => chunkedFiles.dispose(),
      offers: {'volumes', 'storedBytes', 'conditions', 'verifier'},
    );
    late FileSystemBackend encryptedFiles;
    runCapabilityLaw(
      'EncryptedBackend over FileSystemBackend',
      () {
        encryptedFiles = FileSystemBackend(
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
        'move',
        'storedBytes',
        'conditions',
        'verifier',
        'materializer',
      },
    );
  });
}
