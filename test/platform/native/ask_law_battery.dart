// vm-only: builds the filesystem backend on a real folder, with the OS modelled.
@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart';
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:cellar/src/backends/file_system/os/current_file_system_os.dart';
import 'package:test/test.dart';

import '../../batteries/ask_law.dart';
import '../../harness/backup_model_os.dart';
import '../../harness/test_encryption.dart';
import '../../harness/in_memory_backend.dart';
import '../../harness/step_log.dart';
import '../../harness/temp_dir.dart';
import '../../harness/volatile_file_system.dart';

/// A disk that records the durability level of every flush it is asked for.
final class _DurabilityDisk extends VolatileFileSystem {
  final List<String> levels = [];

  @override
  Future<void> flush({
    required List<String> files,
    required List<String> folders,
    required Durability level,
  }) {
    levels.add(level.name);
    return super.flush(files: files, folders: folders, level: level);
  }
}

/// The `excludeFromBackup` ask on each modelled system. It goes through
/// `Cellar` and `BucketConfig`, and the OS seam models the system the cellar
/// opens on: Apple excludes the folder by its flag; the others cannot, and the
/// cellar's `onNotice` says so once.
Future<AskSeen> _excludeSeen(BackupSystem system, Object? value) async {
  final root = await Directory.systemTemp.createTemp('cellar_ask_');
  try {
    final notices = <String>[];
    final os = BackupModelOs(system);
    final roots = StorageRoots(
      persistent: '${root.path}/p',
      purgeable: '${root.path}/c',
    );
    final folder = '${roots.persistent}/app/main';
    return await withFileSystemOs(os, () async {
      final cellar = Cellar(
        name: 'app',
        roots: roots,
        buckets: {'main': BucketConfig(excludeFromBackup: value! as bool)},
        defaultBucket: 'main',
        onNotice: (notice) => notices.add(notice.message),
      );
      await cellar.open();
      await cellar.write('k', Uint8List.fromList([1]));
      await cellar.dispose();
      return AskSeen(os.wouldBackUp(folder), notices: notices);
    });
  } finally {
    await root.delete(recursive: true);
  }
}

/// The outcome each runner must show. A row whose runner changes outcome fails
/// as stale. Apple excludes the folder by its flag; the other three cannot, and
/// say so once through `onNotice`.
const _expectedOutcome = {
  BackupSystem.apple: AskOutcome.kept,
  BackupSystem.android: AskOutcome.declared,
  BackupSystem.linux: AskOutcome.declared,
  BackupSystem.windows: AskOutcome.declared,
};

/// Registers the `ask:` tests of the filesystem backend's ask, one per modelled
/// system. Each asserts the outcome the runner shows against [_expectedOutcome].
void registerAskLawNativeTests() {
  for (final system in BackupSystem.values) {
    test(
      'ask: BucketConfig.excludeFromBackup (${system.name} model)',
      () async {
        final outcome = await askLaw(
          'BucketConfig.excludeFromBackup on ${system.name}',
          values: [false, true],
          observe: (value) => _excludeSeen(system, value),
        );
        expect(
          outcome,
          _expectedOutcome[system],
          reason:
              'BucketConfig.excludeFromBackup on ${system.name}: the outcome '
              'changed',
        );
      },
    );
  }
  _registerRootsAsks();
  _registerWithBackendsNoticeAsk();
  _registerVolumeAsks();
  _registerLifecycleAsks();
  _registerTrustedNowAsk();
  _registerDefaultConstructorAsks();
  _registerBucketConfigAsks();
  _registerEncryptionModeAsk();
  _registerMaterializeAsks();
  _registerVerifyAsk();
  _registerVolumeParameterAsks();
}

/// Registers the `ask:` test of `Cellar.trustedNow` on the standard
/// constructor: a source that answers at the open pass and thirty days later
/// at the pass after the write makes the object old; without one the device
/// clock's two looks keep it.
void _registerTrustedNowAsk() {
  test('ask: Cellar.trustedNow', () async {
    Future<AskSeen> observe(Object? value) async {
      final base = await Directory.systemTemp.createTemp('cellar_ask_trusted_');
      final asked = Completer<void>();
      Future<DateTime?> Function()? source;
      if (value != null) {
        final now = DateTime.now().toUtc();
        var calls = 0;
        source = () async {
          calls++;
          if (calls == 1 && !asked.isCompleted) asked.complete();
          return calls == 1 ? now : now.add(const Duration(days: 30));
        };
      }
      final evictionErrors = <String>[];
      final cellar = Cellar(
        name: 'app',
        roots: StorageRoots(
          persistent: '${base.path}/p',
          purgeable: '${base.path}/c',
        ),
        buckets: {
          'main': BucketConfig(
            lifecycle: Lifecycle(
              maxAge: Duration(days: 7),
              runInterval: Duration(days: 1),
            ),
          ),
        },
        defaultBucket: 'main',
        trustedNow: source,
        onLifecycleError: (failure) => evictionErrors.add(
          '${failure.bucket}/${failure.key}: ${failure.error}',
        ),
      );
      await cellar.open();
      try {
        if (source != null) {
          await asked.future.boundedStep(
            const Duration(seconds: 5),
            'the open pass asks the source',
          );
        }
        await cellar.write('old', Uint8List(10));
        await cellar.runLifecycle();
        expect(evictionErrors, isEmpty);
        return AskSeen(await cellar.exists('old') ? 'kept' : 'deleted');
      } finally {
        await cellar.dispose();
        await base.delete(recursive: true);
      }
    }

    final outcome = await askLaw(
      'Cellar.trustedNow',
      values: <Object?>[null, () async => DateTime.now().toUtc()],
      observe: observe,
    );
    expect(outcome, AskOutcome.kept);
  });
}

/// Registers one native `ask:` test whose outcome must not be the silent one.
void _askNative(
  String name,
  List<Object?> values,
  Future<AskSeen> Function(Object? value) observe, {
  String? metWithoutAction,
}) {
  test(name, () async {
    final outcome = await askLaw(
      name,
      values: values,
      observe: observe,
      metWithoutAction: metWithoutAction,
    );
    expect(
      outcome,
      anyOf(AskOutcome.kept, AskOutcome.declared, AskOutcome.argued),
      reason: '$name: the outcome was silent',
    );
  });
}

/// Runs [body] in a fresh temp folder.
Future<T> _inBase<T>(Future<T> Function(Directory base) body) async {
  final base = await makeTempDir('cellar_ask_');
  addTearDown(() => base.delete(recursive: true));
  return body(base);
}

/// Opens a `Cellar(name:)` over [base] with the given options.
Future<Cellar> _openDefault(
  Directory base, {
  String name = 'app',
  Map<String, BucketConfig>? buckets,
  String defaultBucket = 'main',
  String? keyPrefix,
  CellarEncryption? encryption,
  StorageRoots? roots,
  void Function(LifecycleFailure failure)? onLifecycleError,
  void Function(StorageNotice notice)? onNotice,
}) async {
  final cellar = Cellar(
    name: name,
    buckets: buckets ?? {defaultBucket: const BucketConfig()},
    defaultBucket: defaultBucket,
    keyPrefix: keyPrefix,
    encryption: encryption,
    roots:
        roots ??
        StorageRoots(
          persistent: '${base.path}/support',
          purgeable: '${base.path}/cache',
        ),
    onLifecycleError: onLifecycleError,
    onNotice: onNotice,
  );
  await cellar.open();
  addTearDown(cellar.dispose);
  return cellar;
}

void _registerDefaultConstructorAsks() {
  _askNative(
    'ask: Cellar.buckets',
    <Object?>[
      {'a': const BucketConfig()},
      {'a': const BucketConfig(), 'b': const BucketConfig()},
    ],
    (value) => _inBase((base) async {
      final cellar = await _openDefault(
        base,
        buckets: (value! as Map).cast<String, BucketConfig>(),
        defaultBucket: 'a',
      );
      try {
        await cellar.write('k', Uint8List.fromList([1]), bucket: 'b');
        return const AskSeen('wrote-b');
      } on ArgumentError {
        return const AskSeen('no-b');
      } finally {
        await cellar.dispose();
      }
    }),
  );

  _askNative(
    'ask: Cellar.defaultBucket',
    <Object?>['a', 'b'],
    (value) => _inBase((base) async {
      final cellar = await _openDefault(
        base,
        buckets: {'a': const BucketConfig(), 'b': const BucketConfig()},
        defaultBucket: value! as String,
      );
      await cellar.write('k', Uint8List.fromList([1]));
      final a = File('${base.path}/support/app/a/k').existsSync();
      final b = File('${base.path}/support/app/b/k').existsSync();
      await cellar.dispose();
      return AskSeen('$a/$b');
    }),
  );

  _askNative(
    'ask: Cellar.keyPrefix',
    <Object?>[null, 'p'],
    (value) => _inBase((base) async {
      final cellar = await _openDefault(base, keyPrefix: value as String?);
      await cellar.write('k', Uint8List.fromList([1]));
      final bare = File('${base.path}/support/app/main/k').existsSync();
      final prefixed = File('${base.path}/support/app/main/p/k').existsSync();
      await cellar.dispose();
      return AskSeen('$bare/$prefixed');
    }),
  );

  _askNative(
    'ask: Cellar.encryption',
    <Object?>[null, testEncryption()],
    (value) => _inBase((base) async {
      final cellar = await _openDefault(
        base,
        encryption: value as CellarEncryption?,
      );
      await cellar.write('k', Uint8List.fromList([1, 2, 3]));
      final encrypted = (await cellar.head('k'))!.encrypted;
      await cellar.dispose();
      return AskSeen(encrypted.toString());
    }),
  );

  _askNative(
    'ask: Cellar.roots',
    <Object?>[
      StorageRoots(persistent: 'r1', purgeable: 'c'),
      StorageRoots(persistent: 'r2', purgeable: 'c'),
    ],
    (value) => _inBase((base) async {
      final given = value! as StorageRoots;
      final roots = StorageRoots(
        persistent: '${base.path}/${given.persistent}',
        purgeable: '${base.path}/cache',
      );
      final cellar = await _openDefault(base, roots: roots);
      await cellar.write('k', Uint8List.fromList([1]));
      final r1 = File('${base.path}/r1/app/main/k').existsSync();
      final r2 = File('${base.path}/r2/app/main/k').existsSync();
      await cellar.dispose();
      return AskSeen('$r1/$r2');
    }),
  );

  _askNative(
    'ask: Cellar.name',
    <Object?>['app1', 'app2'],
    (value) => _inBase((base) async {
      final cellar = await _openDefault(base, name: value! as String);
      await cellar.write('k', Uint8List.fromList([1]));
      final first = File('${base.path}/support/app1/main/k').existsSync();
      final second = File('${base.path}/support/app2/main/k').existsSync();
      await cellar.dispose();
      return AskSeen('$first/$second');
    }),
  );

  _askNative(
    'ask: Cellar.onLifecycleError',
    <Object?>[null, (LifecycleFailure failure) {}],
    (value) => withFileSystemOs(VolatileFileSystem(), () async {
      final errors = <String>[];
      final heard = Completer<void>();
      final cellar = Cellar(
        name: 'app',
        roots: StorageRoots(persistent: '/p', purgeable: '/c'),
        buckets: {
          'main': BucketConfig(
            lifecycle: Lifecycle(
              maxBytes: 10,
              runInterval: const Duration(milliseconds: 20),
              canEvict: (_) => throw StateError('refused'),
            ),
          ),
        },
        defaultBucket: 'main',
        onLifecycleError: value == null
            ? null
            : (failure) {
                errors.add(
                  '${failure.bucket}/${failure.key ?? 'null'}/'
                  '${failure.error.runtimeType}',
                );
                if (!heard.isCompleted) heard.complete();
              },
      );
      await cellar.open();
      await cellar.write('k1', Uint8List(10));
      await cellar.write('k2', Uint8List(10));
      if (value != null) {
        await heard.future.boundedStep(
          const Duration(seconds: 5),
          'the eviction error is heard',
        );
      }
      await cellar.dispose();
      return AskSeen(errors.isEmpty ? 'none' : errors.join(','));
    }),
  );

  _askNative(
    'ask: Cellar.onNotice',
    <Object?>[null, (StorageNotice notice) {}],
    (value) => withFileSystemOs(VolatileFileSystem(), () async {
      final notices = <String>[];
      final cellar = Cellar(
        name: 'app',
        roots: StorageRoots(persistent: '/p', purgeable: '/c'),
        buckets: {'main': const BucketConfig(excludeFromBackup: true)},
        defaultBucket: 'main',
        onNotice: value == null
            ? null
            : (notice) => notices.add(notice.message),
      );
      await cellar.open();
      await cellar.write('k', Uint8List(1));
      await cellar.dispose();
      return AskSeen(notices.isEmpty ? 'none' : 'noticed');
    }),
  );

  _askNative(
    'ask: Cellar.heldStoreWait',
    <Object?>[null, Duration(milliseconds: 1)],
    (value) => withFileSystemOs(VolatileFileSystem(), () async {
      final cellar = Cellar(
        name: 'app',
        roots: StorageRoots(persistent: '/p', purgeable: '/c'),
        buckets: {'main': const BucketConfig()},
        defaultBucket: 'main',
        heldStoreWait: value as Duration?,
      );
      await cellar.open();
      await cellar.write('k', Uint8List(1));
      final read = (await cellar.read('k')).length;
      await cellar.dispose();
      return AskSeen('read $read');
    }),
    metWithoutAction:
        'a folder store is held by no other instance, so nothing waits for a '
        'held store on this platform; the bound applies to the web backend',
  );
}

void _registerBucketConfigAsks() {
  _askNative(
    'ask: BucketConfig.checksum',
    <Object?>[false, true],
    (value) => _inBase((base) async {
      final cellar = await _openDefault(
        base,
        buckets: {'main': BucketConfig(checksum: value! as bool)},
      );
      await cellar.write('k', Uint8List.fromList([1, 2, 3]));
      final outcome = await cellar.verify('k');
      await cellar.dispose();
      return AskSeen(outcome.name);
    }),
  );

  _askNative(
    'ask: BucketConfig.durability',
    <Object?>[Durability.relaxed, Durability.strict],
    (value) {
      final disk = _DurabilityDisk();
      return withFileSystemOs(disk, () async {
        final cellar = Cellar(
          name: 'app',
          roots: StorageRoots(persistent: '/p', purgeable: '/c'),
          buckets: {'main': BucketConfig(durability: value! as Durability)},
          defaultBucket: 'main',
        );
        await cellar.open();
        await cellar.write('k', Uint8List(1));
        await cellar.dispose();
        return AskSeen(disk.levels.toSet().join(','));
      });
    },
  );

  _askNative(
    'ask: BucketConfig.lifecycle',
    <Object?>[
      null,
      Lifecycle(maxBytes: 10, runInterval: const Duration(days: 1)),
    ],
    (value) => _inBase((base) async {
      final evictionErrors = <String>[];
      final cellar = await _openDefault(
        base,
        buckets: {'main': BucketConfig(lifecycle: value as Lifecycle?)},
        onLifecycleError: (failure) => evictionErrors.add(
          '${failure.bucket}/${failure.key}: ${failure.error}',
        ),
      );
      await cellar.runLifecycle();
      await cellar.write('k1', Uint8List(10));
      await cellar.write('k2', Uint8List(10));
      await cellar.runLifecycle();
      expect(evictionErrors, isEmpty);
      final count = (await cellar.listKeys('')).length;
      await cellar.dispose();
      return AskSeen(count.toString());
    }),
  );

  _askNative(
    'ask: BucketConfig.verifyReads',
    <Object?>[false, true],
    (value) => _inBase((base) async {
      final cellar = await _openDefault(
        base,
        buckets: {
          'main': BucketConfig(checksum: true, verifyReads: value! as bool),
        },
      );
      await cellar.write('k', Uint8List.fromList('abcd'.codeUnits));
      File('${base.path}/support/app/main/k')
          .writeAsBytesSync('wxyz'.codeUnits);
      String outcome;
      try {
        await cellar.read('k');
        outcome = 'read';
      } on CorruptedObjectError {
        outcome = 'refused';
      }
      await cellar.dispose();
      return AskSeen(outcome);
    }),
  );
}

/// What a bucket opened with [config] does in a cellar with encryption, over a
/// store that already holds a plain and an encrypted object. A write is shown
/// as the file it left, `plain` or `encrypted`; a call that fails as its error.
Future<AskSeen> _encryptionModeSeen(BucketConfig config) =>
    _inBase((base) async {
      final body = Uint8List.fromList('the body'.codeUnits);
      final before = await _openDefault(
        base,
        buckets: const {
          'main': BucketConfig(encryptionMode: EncryptionMode.byDefault),
        },
        encryption: testEncryption(),
      );
      await before.write('was-plain', body, encrypt: false);
      await before.write('was-encrypted', body, encrypt: true);
      await before.dispose();

      final cellar = await _openDefault(
        base,
        buckets: {'main': config},
        encryption: testEncryption(),
      );
      File file(String key) => File('${base.path}/support/app/main/$key');
      Future<String> written(String key, {bool? encrypt}) async {
        try {
          await cellar.write(key, body, encrypt: encrypt);
        } on ArgumentError {
          expect(file(key).existsSync(), isFalse);
          return 'ArgumentError';
        } on CapabilityMissingError {
          expect(file(key).existsSync(), isFalse);
          return 'CapabilityMissingError';
        }
        expect(await cellar.read(key), body);
        final stored = String.fromCharCodes(file(key).readAsBytesSync());
        return stored == 'the body' ? 'plain' : 'encrypted';
      }

      Future<String> read(String key) async {
        try {
          expect(await cellar.read(key), body);
          return 'read';
        } on PlainObjectError {
          return 'PlainObjectError';
        } on EncryptionKeyMissingError {
          return 'EncryptionKeyMissingError';
        }
      }

      final seen = [
        'write: ${await written('untold')}',
        'write as plain: ${await written('plain', encrypt: false)}',
        'write encrypted: ${await written('encrypted', encrypt: true)}',
        'plain object: ${await read('was-plain')}',
        'encrypted object: ${await read('was-encrypted')}',
      ];
      await cellar.dispose();
      return AskSeen(seen.join(', '));
    });

void _registerEncryptionModeAsk() {
  test('ask: BucketConfig.encryptionMode', () async {
    final seen = <EncryptionMode, Object?>{};
    final outcome = await askLaw(
      'ask: BucketConfig.encryptionMode',
      values: EncryptionMode.values,
      observe: (value) async {
        final mode = value! as EncryptionMode;
        final answer = await _encryptionModeSeen(
          BucketConfig(encryptionMode: mode),
        );
        seen[mode] = answer.seen;
        return answer;
      },
    );
    expect(outcome, AskOutcome.kept);
    expect(seen, {
      EncryptionMode.required:
          'write: encrypted, write as plain: ArgumentError, '
          'write encrypted: encrypted, plain object: PlainObjectError, '
          'encrypted object: read',
      EncryptionMode.byDefault:
          'write: encrypted, write as plain: plain, '
          'write encrypted: encrypted, plain object: read, '
          'encrypted object: read',
      EncryptionMode.onRequest:
          'write: plain, write as plain: plain, '
          'write encrypted: encrypted, plain object: read, '
          'encrypted object: read',
      EncryptionMode.none:
          'write: plain, write as plain: plain, '
          'write encrypted: CapabilityMissingError, plain object: read, '
          'encrypted object: EncryptionKeyMissingError',
    });
    expect(
      (await _encryptionModeSeen(const BucketConfig())).seen,
      seen[EncryptionMode.required],
      reason: 'the default is required',
    );
  });
}

void _registerMaterializeAsks() {
  _askNative(
    'ask: Cellar.materialize.bucket',
    <Object?>['a', 'b'],
    (value) => _inBase((base) async {
      final a = fileSystemBackendWithSeams('${base.path}/a');
      final b = fileSystemBackendWithSeams('${base.path}/b');
      final cellar = Cellar.withBackends({'a': a, 'b': b}, defaultBucket: 'a');
      await cellar.open();
      await cellar.write('k', Uint8List.fromList('A'.codeUnits), bucket: 'a');
      await cellar.write('k', Uint8List.fromList('B'.codeUnits), bucket: 'b');
      final handle = await cellar.materialize(
        'k',
        bucket: value! as String,
      ) as MaterializedFile;
      final text = File(handle.path).readAsStringSync();
      await handle.dispose();
      await cellar.dispose();
      await a.dispose();
      await b.dispose();
      return AskSeen(text);
    }),
  );

  _askNative(
    'ask: Cellar.materialize.decrypt',
    <Object?>[true, false],
    (value) => _inBase((base) async {
      final backend = fileSystemBackendWithSeams('${base.path}/a');
      final cellar = Cellar.withBackends(
        {'a': backend},
        defaultBucket: 'a',
        encryption: testEncryption(),
      );
      await cellar.open();
      await cellar.write('k', Uint8List.fromList('plain'.codeUnits));
      final handle = await cellar.materialize(
        'k',
        decrypt: value! as bool,
      ) as MaterializedFile;
      final text = String.fromCharCodes(File(handle.path).readAsBytesSync());
      await handle.dispose();
      await cellar.dispose();
      await backend.dispose();
      return AskSeen(text == 'plain' ? 'plain' : 'cipher');
    }),
  );

  _askNative(
    'ask: Cellar.materialize.privateCopy',
    <Object?>[false, true],
    (value) => _inBase((base) async {
      final backend = fileSystemBackendWithSeams('${base.path}/a');
      final cellar = Cellar.withBackends({'a': backend}, defaultBucket: 'a');
      await cellar.open();
      await cellar.write('k', Uint8List.fromList('orig'.codeUnits));
      final handle = await cellar.materialize(
        'k',
        privateCopy: value! as bool,
      ) as MaterializedFile;
      File(handle.path).writeAsBytesSync('EVIL'.codeUnits);
      final stored = String.fromCharCodes(await cellar.read('k'));
      await handle.dispose();
      await cellar.dispose();
      await backend.dispose();
      return AskSeen(stored);
    }),
  );
}

void _registerVerifyAsk() {
  _askNative(
    'ask: Cellar.verify.bucket',
    <Object?>['a', 'b'],
    (value) => _inBase((base) async {
      final a = fileSystemBackendWithSeams('${base.path}/a', checksum: true);
      final b = fileSystemBackendWithSeams('${base.path}/b', checksum: true);
      final cellar = Cellar.withBackends({'a': a, 'b': b}, defaultBucket: 'a');
      await cellar.open();
      await cellar.write('k', Uint8List.fromList([1]), bucket: 'a');
      String outcome;
      try {
        outcome = (await cellar.verify('k', bucket: value! as String)).name;
      } on ObjectNotFoundError {
        outcome = 'missing';
      }
      await cellar.dispose();
      await a.dispose();
      await b.dispose();
      return AskSeen(outcome);
    }),
  );
}

void _registerVolumeParameterAsks() {
  Future<(Cellar, Volumes)> volumeCellar(Directory base) async {
    final a = fileSystemBackendWithSeams('${base.path}/a');
    final b = fileSystemBackendWithSeams('${base.path}/b');
    addTearDown(a.dispose);
    addTearDown(b.dispose);
    final cellar = Cellar.withBackends({'a': a, 'b': b}, defaultBucket: 'a');
    await cellar.open();
    addTearDown(cellar.dispose);
    return (cellar, cellar.volumes);
  }

  _askNative(
    'ask: Volumes.create.bucket',
    <Object?>['a', 'b'],
    (value) => _inBase((base) async {
      final (cellar, volumes) = await volumeCellar(base);
      await volumes.create('v', bucket: value! as String);
      final a = (await volumes.list(bucket: 'a')).join(',');
      final b = (await volumes.list(bucket: 'b')).join(',');
      await cellar.dispose();
      return AskSeen('$a|$b');
    }),
  );

  _askNative(
    'ask: Volumes.list.bucket',
    <Object?>['a', 'b'],
    (value) => _inBase((base) async {
      final (cellar, volumes) = await volumeCellar(base);
      await volumes.create('x', bucket: 'a');
      await volumes.create('y', bucket: 'b');
      final listed = (await volumes.list(bucket: value! as String)).join(',');
      await cellar.dispose();
      return AskSeen(listed);
    }),
  );

  _askNative(
    'ask: Volumes.list.prefix',
    <Object?>['x', ''],
    (value) => _inBase((base) async {
      final (cellar, volumes) = await volumeCellar(base);
      await volumes.create('x/1', bucket: 'a');
      await volumes.create('y/2', bucket: 'a');
      final listed = (await volumes.list(prefix: value! as String)).join(',');
      await cellar.dispose();
      return AskSeen(listed);
    }),
  );

  _askNative(
    'ask: Volumes.size.bucket',
    <Object?>['a', 'b'],
    (value) => _inBase((base) async {
      final (cellar, volumes) = await volumeCellar(base);
      final a = await volumes.create('v', bucket: 'a') as VolumeDirectory;
      final b = await volumes.create('v', bucket: 'b') as VolumeDirectory;
      Directory(a.path).createSync(recursive: true);
      Directory(b.path).createSync(recursive: true);
      File('${a.path}/f').writeAsBytesSync(List<int>.filled(10, 1));
      File('${b.path}/f').writeAsBytesSync(List<int>.filled(20, 1));
      final size = await volumes.size('v', bucket: value! as String);
      await cellar.dispose();
      return AskSeen(size.toString());
    }),
  );

  _askNative(
    'ask: Volumes.delete.bucket',
    <Object?>['a', 'b'],
    (value) => _inBase((base) async {
      final (cellar, volumes) = await volumeCellar(base);
      await volumes.create('v', bucket: 'a');
      await volumes.create('v', bucket: 'b');
      await volumes.delete('v', bucket: value! as String);
      final a = (await volumes.list(bucket: 'a')).join(',');
      final b = (await volumes.list(bucket: 'b')).join(',');
      await cellar.dispose();
      return AskSeen('$a|$b');
    }),
  );

  _askNative(
    'ask: Volumes.copy.bucket',
    <Object?>['a', 'b'],
    (value) => _inBase((base) async {
      final (cellar, volumes) = await volumeCellar(base);
      final a = await volumes.create('src', bucket: 'a') as VolumeDirectory;
      final b = await volumes.create('src', bucket: 'b') as VolumeDirectory;
      Directory(a.path).createSync(recursive: true);
      Directory(b.path).createSync(recursive: true);
      File('${a.path}/f').writeAsBytesSync(List<int>.filled(10, 1));
      File('${b.path}/f').writeAsBytesSync(List<int>.filled(20, 1));
      final bucket = value! as String;
      await volumes.copy('src', 'dst', bucket: bucket, toBucket: 'b');
      final size = await volumes.size('dst', bucket: 'b');
      await cellar.dispose();
      return AskSeen(size.toString());
    }),
  );

  _askNative(
    'ask: Volumes.copy.toBucket',
    <Object?>['a', 'b'],
    (value) => _inBase((base) async {
      final (cellar, volumes) = await volumeCellar(base);
      await volumes.create('src', bucket: 'a');
      await volumes.copy('src', 'dst', bucket: 'a', toBucket: value! as String);
      final a = (await volumes.list(bucket: 'a')).join(',');
      final b = (await volumes.list(bucket: 'b')).join(',');
      await cellar.dispose();
      return AskSeen('$a|$b');
    }),
  );

  _askNative(
    'ask: Volumes.move.bucket',
    <Object?>['a', 'b'],
    (value) => _inBase((base) async {
      final (cellar, volumes) = await volumeCellar(base);
      await volumes.create('src', bucket: 'a');
      String outcome;
      try {
        await volumes.move('src', 'dst', bucket: value! as String);
        outcome = 'moved';
      } on ObjectNotFoundError {
        outcome = 'missing';
      }
      final a = (await volumes.list(bucket: 'a')).join(',');
      await cellar.dispose();
      return AskSeen('$a:$outcome');
    }),
  );

  _askNative(
    'ask: Volumes.move.toBucket',
    <Object?>['a', 'b'],
    (value) => _inBase((base) async {
      final (cellar, volumes) = await volumeCellar(base);
      await volumes.create('src', bucket: 'a');
      await volumes.move('src', 'dst', bucket: 'a', toBucket: value! as String);
      final a = (await volumes.list(bucket: 'a')).join(',');
      final b = (await volumes.list(bucket: 'b')).join(',');
      await cellar.dispose();
      return AskSeen('$a|$b');
    }),
  );
}

/// The roots that hold a bucket's folder after one write: each root whose
/// `app/main` folder exists, in the order the roots are named.
Future<List<String>> _placedUnder(
  StorageRoots roots,
  BucketConfig config,
) async {
  final cellar = Cellar(
    name: 'app',
    roots: roots,
    buckets: {'main': config},
    defaultBucket: 'main',
  );
  await cellar.open();
  await cellar.write('k', Uint8List.fromList([1]));
  await cellar.dispose();
  return [
    for (final root in [
      roots.persistent,
      roots.purgeable,
      if (roots.noBackup != null) roots.noBackup!,
    ])
      if (Directory('$root/app/main').existsSync()) root,
  ];
}

/// Registers the `ask:` tests of the three places in [StorageRoots]. Each runs
/// a real write in temporary folders and names the root that holds the bucket.
void _registerRootsAsks() {
  Future<T> inRoots<T>(Future<T> Function(String base) body) async {
    final base = await Directory.systemTemp.createTemp('cellar_roots_');
    try {
      return await body(base.path);
    } finally {
      await base.delete(recursive: true);
    }
  }

  test('ask: StorageRoots.persistent', () async {
    await inRoots((base) async {
      final placed = await _placedUnder(
        StorageRoots(persistent: '$base/p', purgeable: '$base/c'),
        const BucketConfig(),
      );
      expect(placed, ['$base/p']);
    });
  });

  test('ask: StorageRoots.purgeable', () async {
    await inRoots((base) async {
      final placed = await _placedUnder(
        StorageRoots(persistent: '$base/p', purgeable: '$base/c'),
        BucketConfig(lifecycle: Lifecycle.cache(maxBytes: 1 << 20)),
      );
      expect(placed, ['$base/c']);
    });
  });

  test('ask: StorageRoots.noBackup', () async {
    await inRoots((base) async {
      final placed = await _placedUnder(
        StorageRoots(
          persistent: '$base/p',
          purgeable: '$base/c',
          noBackup: '$base/n',
        ),
        const BucketConfig(excludeFromBackup: true),
      );
      expect(placed, ['$base/n']);
    });
  });
}

/// A backend whose storage the system may delete: the facade's notice tells
/// the caller so when `Cellar.withBackends` was given `onNotice`.
final class _BestEffortWrapper extends ForwardingBackend {
  _BestEffortWrapper(super.inner);

  @override
  BackendCapabilities get capabilities => _capabilities;

  late final BackendCapabilities _capabilities = BackendCapabilities(
    volumes: null,
    mover: null,
    storedBytes: null,
    conditions: inner.capabilities.conditions,
    encryption: inner.capabilities.encryption,
    otherWriters: null,
    verifier: null,
    materializer: null,
    persistence: const _BestEffort(),
    leftovers: inner.capabilities.leftovers,
    ageStamps: inner.capabilities.ageStamps,
    clearer: null,
    keyLocks: null,
    storeAccess: null,
  );
}

final class _BestEffort implements PersistencePermission {
  const _BestEffort();

  @override
  Future<StoragePersistence> state() async => StoragePersistence.bestEffort;

  @override
  Future<StoragePersistence> request() async => StoragePersistence.bestEffort;
}

/// Observes `Volumes.create`'s form on the filesystem: null takes the store's
/// default (a directory), `directory` makes one, and `indexedDb` is refused.
Future<AskSeen> _createFormSeen(Object? value) async {
  final base = await Directory.systemTemp.createTemp('cellar_ask_form_');
  try {
    final cellar = Cellar(
      name: 'app',
      roots: StorageRoots(
        persistent: '${base.path}/p',
        purgeable: '${base.path}/c',
      ),
      buckets: {'main': const BucketConfig()},
      defaultBucket: 'main',
    );
    await cellar.open();
    try {
      final volume = await cellar.volumes.create(
        'v',
        form: value as VolumeForm?,
      );
      return AskSeen(volume.runtimeType.toString());
    } on CapabilityMissingError {
      return const AskSeen('CapabilityMissingError');
    } finally {
      await cellar.dispose();
    }
  } finally {
    await base.delete(recursive: true);
  }
}

/// The roots that hold the bucket under [lifecycle], by kind, in a fresh
/// folder pair: `persistent` or `purgeable`.
Future<List<String>> _placedWith(Lifecycle lifecycle) async {
  final base = await Directory.systemTemp.createTemp('cellar_ask_lifecycle_');
  try {
    final roots = StorageRoots(
      persistent: '${base.path}/p',
      purgeable: '${base.path}/c',
    );
    final placed = await _placedUnder(
      roots,
      BucketConfig(lifecycle: lifecycle),
    );
    return [
      for (final root in placed)
        if (root == roots.persistent)
          'persistent'
        else if (root == roots.purgeable)
          'purgeable'
        else
          'other',
    ];
  } finally {
    await base.delete(recursive: true);
  }
}

/// Registers the `ask:` tests of `Lifecycle.purgeable`: each places the bucket
/// under the root the flag names.
void _registerLifecycleAsks() {
  test('ask: Lifecycle.purgeable', () async {
    final outcome = await askLaw(
      'Lifecycle.purgeable',
      values: [false, true],
      observe: (value) async => AskSeen(
        (await _placedWith(Lifecycle(purgeable: value! as bool))).join(','),
      ),
    );
    expect(outcome, AskOutcome.kept);
  });

  test('ask: Lifecycle.cache.purgeable', () async {
    final outcome = await askLaw(
      'Lifecycle.cache.purgeable',
      values: [false, true],
      observe: (value) async => AskSeen(
        (await _placedWith(Lifecycle.cache(purgeable: value! as bool)))
            .join(','),
      ),
    );
    expect(outcome, AskOutcome.kept);
  });

  test('ask: Lifecycle.scratch.purgeable', () async {
    final outcome = await askLaw(
      'Lifecycle.scratch.purgeable',
      values: [false, true],
      observe: (value) async => AskSeen(
        (await _placedWith(Lifecycle.scratch(purgeable: value! as bool)))
            .join(','),
      ),
    );
    expect(outcome, AskOutcome.kept);
  });
}

/// Registers the `ask:` tests of the volume form and the forms a bucket hosts.
void _registerVolumeAsks() {
  test('ask: Volumes.create.form', () async {
    final outcome = await askLaw(
      'Volumes.create.form on the filesystem',
      values: [null, VolumeForm.directory, VolumeForm.indexedDb],
      observe: _createFormSeen,
    );
    expect(outcome, AskOutcome.kept);
  });

  test('ask: Volumes.forms.bucket', () async {
    final base = await Directory.systemTemp.createTemp('cellar_ask_forms_');
    try {
      final withVolumes = fileSystemBackendWithSeams('${base.path}/main');
      final without = InMemoryBackend();
      final cellar = Cellar.withBackends({
        'main': withVolumes,
        'plain': without,
      }, defaultBucket: 'main');
      await cellar.open();
      try {
        final outcome = await askLaw(
          'Volumes.forms.bucket',
          values: [null, 'plain'],
          observe: (value) async {
            try {
              final forms = await cellar.volumes.forms(
                bucket: value as String?,
              );
              return AskSeen([for (final form in forms) form.name]..sort());
            } on CapabilityMissingError {
              return const AskSeen('CapabilityMissingError');
            }
          },
        );
        expect(outcome, AskOutcome.kept);
      } finally {
        await cellar.dispose();
        await withVolumes.dispose();
        await without.dispose();
      }
    } finally {
      await base.delete(recursive: true);
    }
  });
}

/// Registers the ask test of `Cellar.withBackends`'s notice callback: a notice
/// the facade sends reaches it.
void _registerWithBackendsNoticeAsk() {
  test('ask: Cellar.withBackends.onNotice', () async {
    final outcome = await askLaw(
      'Cellar.withBackends.onNotice',
      values: <Object?>[null, (StorageNotice notice) {}],
      observe: (value) async {
        final notices = <String>[];
        final callback = value as void Function(StorageNotice)?;
        final cellar = Cellar.withBackends(
          {'main': _BestEffortWrapper(InMemoryBackend())},
          defaultBucket: 'main',
          onNotice: callback == null
              ? null
              : (notice) {
                  notices.add(notice.message);
                },
        );
        await cellar.open();
        await cellar.dispose();
        return AskSeen(notices.isEmpty ? 'none' : 'noticed', notices: notices);
      },
    );
    expect(outcome, AskOutcome.kept);
  });
}
