/// Conditional changes on the filesystem: the battery every stack runs, over
/// the stacks a filesystem bucket is built into, and the cases only a store
/// with files, locks and a clock can have.
library;

import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:cellar/cellar_lowlevel.dart'
    show
        BackendCapabilities,
        ChunkedBackend,
        CapabilityMissingError,
        EncryptedBackend,
        FileNotFoundError,
        ForwardingBackend,
        ObjectInfo,
        PreconditionFailedError,
        StorageBackend,
        StorageScope,
        WriteError,
        WriteOptions;
import 'package:cellar/src/backends/file_system/file_system_backend_native.dart';
import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:test/test.dart';

import '../../batteries/conditions_battery.dart';
import '../../harness/fake_encryptor.dart';
import '../../harness/holding_disk.dart';
import '../../harness/temp_dir.dart';
import '../../harness/volatile_file_system.dart';

/// A stack built over a filesystem backend.
typedef StorageWrap = StorageBackend Function(FileSystemBackend backend);

/// Every file under [root] on [os], relative to it and sorted.
Future<List<String>> _filesUnder(FileSystemOs os, String root) async => [
  await for (final entry in os.listFolder(root, recursive: true))
    if (entry.isFile) entry.path.substring(root.length),
]..sort();

void registerFileSystemConditionsTests() {
  group('conditions on the filesystem', () {
    late Directory tempRoot;
    var counter = 0;
    setUpAll(() async => tempRoot = await makeTempDir('conditions_fs_'));
    tearDownAll(() async {
      try {
        await tempRoot.delete(recursive: true);
      } on FileSystemException {
        // Best-effort cleanup of a temp folder.
      }
    });

    ConditionsStack onDisk({StorageWrap? wrap}) {
      final root = '${tempRoot.path}/${counter++}';
      final backend = FileSystemBackend(root);
      return (
        stack: wrap == null ? backend : wrap(backend),
        files: () => _filesUnder(FileSystemOs.current(), root),
        close: null,
      );
    }

    ConditionsStack onVolatile({StorageWrap? wrap}) {
      final os = VolatileFileSystem();
      final root = '/volatile/${counter++}';
      final backend = FileSystemBackend(root, os: os);
      return (
        stack: wrap == null ? backend : wrap(backend),
        files: () => _filesUnder(os, root),
        close: null,
      );
    }

    runConditionsBattery('FileSystemBackend', onDisk, conditions: true);
    runConditionsBattery(
      'FileSystemBackend over VolatileFileSystem',
      onVolatile,
      conditions: true,
    );
    runConditionsBattery(
      'EncryptedBackend over FileSystemBackend',
      () => onVolatile(
        wrap: (backend) => EncryptedBackend(
          inner: backend,
          encryptor: FakeEncryptor(),
          keyResolver: const FixedKeyResolver('conditions-key'),
        ),
      ),
      conditions: true,
    );
    runConditionsBattery(
      'ChunkedBackend over FileSystemBackend',
      () => onVolatile(wrap: (backend) => ChunkedBackend(backing: backend)),
      conditions: true,
    );

    _twoInstances();
    _clock();
    _versions();
    _model();
    _patch();
  });
}

/// A stack that offers nothing: what a backend without conditions looks like.
final class _NoConditions extends ForwardingBackend {
  _NoConditions(super.inner);

  @override
  BackendCapabilities get capabilities => const BackendCapabilities.none();
}

/// Started together, two patches of different names of one object's metadata
/// both land.
Future<int> _lostPatches(
  StorageScope first,
  StorageScope second,
  Future<void> Function() write,
  Future<Map<String, String>> Function() metadata,
) async {
  var lost = 0;
  for (var round = 0; round < 200; round++) {
    await write();
    await Future.wait([
      first.patchMetadata('k', set: {'a': '$round'}),
      second.patchMetadata('k', set: {'b': '$round'}),
    ]);
    final now = await metadata();
    if (now['a'] != '$round' || now['b'] != '$round') lost++;
  }
  return lost;
}

void _patch() {
  group('patchMetadata', () {
    Future<void> plain(FileSystemBackend backend) => backend.write(
      'k',
      _bytes(10, 1),
      const WriteOptions(contentType: 'type/p', metadata: {'keep': 'me'}),
    );

    test('two patches started together on one instance both land', () async {
      final backend = FileSystemBackend('/store', os: VolatileFileSystem());
      final scope = StorageScope(backend);

      final lost = await _lostPatches(
        scope,
        StorageScope(backend),
        () => plain(backend),
        () async => (await backend.head('k'))!.metadata,
      );

      expect(lost, 0);
      expect((await backend.head('k'))!.metadata['keep'], 'me');
      expect((await backend.head('k'))!.contentType, 'type/p');
    });

    test('two patches started together from two instances on one disk both '
        'land', () async {
      final disk = VolatileFileSystem();
      final a = FileSystemBackend('/store', os: disk);
      final b = FileSystemBackend('/store', os: disk);

      final lost = await _lostPatches(
        StorageScope(a),
        StorageScope(b),
        () => plain(a),
        () async => (await a.head('k'))!.metadata,
      );

      expect(lost, 0);
    });

    test('on a stack without conditions a patch works as before, and '
        'ifMatch is refused', () async {
      final backend = FileSystemBackend('/store', os: VolatileFileSystem());
      final scope = StorageScope(_NoConditions(backend));
      await plain(backend);

      await scope.patchMetadata('k', set: {'a': '1'}, remove: ['keep']);

      expect((await backend.head('k'))!.metadata, {'a': '1'});
      await expectLater(
        scope.patchMetadata('k', set: {'a': '2'}, ifMatch: 'x-y'),
        throwsA(
          isA<CapabilityMissingError>().having(
            (e) => e.capability,
            'capability',
            'conditions',
          ),
        ),
      );
      expect((await backend.head('k'))!.metadata, {'a': '1'});
    });

    test('with a stale version it fails and leaves the metadata as it '
        'was', () async {
      final backend = FileSystemBackend('/store', os: VolatileFileSystem());
      final scope = StorageScope(backend, keyPrefix: 'u');
      await scope.write(
        'k',
        _bytes(10, 1),
        const WriteOptions(metadata: {'keep': 'me'}),
      );
      final stale = (await scope.head('k'))!.version!;
      await scope.patchMetadata('k', set: {'a': '1'});
      final before = await scope.head('k');

      await expectLater(
        scope.patchMetadata('k', set: {'b': '2'}, ifMatch: stale),
        throwsA(
          isA<PreconditionFailedError>()
              .having((e) => e.key, 'key', 'k')
              .having((e) => e.expected, 'expected', stale)
              .having((e) => e.actual, 'actual', before!.version),
        ),
      );
      await expectLater(
        scope.patchMetadata('absent', set: {'b': '2'}, ifMatch: stale),
        throwsA(
          isA<PreconditionFailedError>().having((e) => e.actual, 'a', isNull),
        ),
      );
      expect((await scope.head('k'))!.metadata, before.metadata);
      expect((await scope.head('k'))!.version, before.version);

      await scope.patchMetadata('k', set: {'b': '2'}, ifMatch: before.version);
      expect((await scope.head('k'))!.metadata, {
        'keep': 'me',
        'a': '1',
        'b': '2',
      });
    });

    test('a missing object is a FileNotFoundError, and an object that keeps '
        'changing a WriteError after sixteen attempts', () async {
      final backend = FileSystemBackend('/store', os: VolatileFileSystem());
      await expectLater(
        StorageScope(backend).patchMetadata('absent', set: {'a': '1'}),
        throwsA(isA<FileNotFoundError>()),
      );

      await plain(backend);
      var heads = 0;
      final restless = _Restless(backend, () => heads++);
      await expectLater(
        StorageScope(restless).patchMetadata('k', set: {'a': '1'}),
        throwsA(isA<WriteError>().having((e) => e.key, 'key', 'k')),
      );
      expect(heads, 16);
    });
  });
}

/// A backend whose object is changed by someone else after each head, so a
/// conditional change on what the head showed always fails.
final class _Restless extends ForwardingBackend {
  _Restless(FileSystemBackend super.inner, this._onHead);

  final void Function() _onHead;

  @override
  Future<ObjectInfo?> head(String key) async {
    final info = await super.head(key);
    _onHead();
    await (inner as FileSystemBackend).write(
      key,
      Uint8List.fromList([1, 2, 3]),
      WriteOptions(
        contentType: info?.contentType,
        metadata: info?.metadata ?? const {},
      ),
    );
    return info;
  }
}

const _bound = Duration(seconds: 10);

/// Long enough for a waiting instance to show that it has not gone on.
const _settle = Duration(milliseconds: 150);

Uint8List _bytes(int length, int value) =>
    Uint8List.fromList(List.filled(length, value));

WriteOptions _by(String writer, {bool ifAbsent = false, String? ifMatch}) =>
    WriteOptions(
      contentType: 'type/$writer',
      metadata: {'writer': writer},
      ifAbsent: ifAbsent,
      ifMatch: ifMatch,
    );

bool _bodyTempRename(String from, String to) =>
    from.contains(FileSystemBackend.writeTempSuffix) &&
    !to.endsWith('.meta.json');

bool _sidecarRename(String from, String to) => to.endsWith('.meta.json');

bool _bodyTempFlush(List<String> files) =>
    files.any((file) => file.contains(FileSystemBackend.writeTempSuffix));

Future<void> _expectObject(
  FileSystemBackend backend,
  String key,
  Uint8List bytes,
  String writer,
) async {
  final info = (await backend.head(key))!;
  expect(info.size, bytes.length);
  expect(info.contentType, 'type/$writer');
  expect(info.metadata, {'writer': writer});
  expect(await backend.read(key), bytes);
}

Future<void> _expectNoTemps(FileSystemOs os) async {
  final files = await _filesUnder(os, '/store');
  expect(
    files.where((file) => file.contains(FileSystemBackend.writeTempSuffix)),
    isEmpty,
    reason: 'a write temp was left: $files',
  );
}

void _twoInstances() {
  group('two instances on one disk', () {
    late HoldingDisk disk;
    late FileSystemBackend a;
    late FileSystemBackend b;

    setUp(() {
      disk = HoldingDisk();
      a = FileSystemBackend('/store', os: disk);
      b = FileSystemBackend('/store', os: disk);
    });

    test('an ifMatch write held after its fill fails when the other instance '
        'overwrites the key, and leaves that write whole', () async {
      await a.write('k', _bytes(10, 1), _by('first'));
      final version = (await a.head('k'))!.version!;
      final held = disk.holdNextFlush(_bodyTempFlush);
      final writeA = a.write('k', _bytes(20, 2), _by('a', ifMatch: version));
      await held.reached.timeout(_bound);

      await b.write('k', _bytes(30, 3), _by('b'));
      final failed = expectLater(
        writeA,
        throwsA(
          isA<PreconditionFailedError>()
              .having((e) => e.key, 'key', 'k')
              .having((e) => e.expected, 'expected', version),
        ),
      );
      held.release();
      await failed.timeout(_bound);

      await _expectObject(b, 'k', _bytes(30, 3), 'b');
      await _expectNoTemps(disk);
    });

    test('an ifAbsent write held after its fill fails when the other '
        'instance creates the key, and leaves that write whole', () async {
      final held = disk.holdNextFlush(_bodyTempFlush);
      final writeA = a.write('k', _bytes(20, 2), _by('a', ifAbsent: true));
      await held.reached.timeout(_bound);

      await b.write('k', _bytes(30, 3), _by('b'));
      final failed = expectLater(
        writeA,
        throwsA(
          isA<PreconditionFailedError>()
              .having((e) => e.expected, 'expected', isNull)
              .having((e) => e.actual, 'actual', isNotNull),
        ),
      );
      held.release();
      await failed.timeout(_bound);

      await _expectObject(b, 'k', _bytes(30, 3), 'b');
      await _expectNoTemps(disk);
    });

    test('a change between the early check and the commit is caught: a '
        'streamed ifMatch write whose stream is still open', () async {
      await a.write('k', _bytes(10, 1), _by('first'));
      final version = (await a.head('k'))!.version!;
      final listening = Completer<void>();
      final controller = StreamController<List<int>>(
        onListen: listening.complete,
      );
      final writeA = a.writeStream(
        'k',
        controller.stream,
        _by('a', ifMatch: version),
      );
      await listening.future.timeout(_bound);
      controller.add(_bytes(20, 2));

      await b.write('k', _bytes(30, 3), _by('b'));
      final failed = expectLater(
        writeA,
        throwsA(isA<PreconditionFailedError>()),
      );
      await controller.close();
      await failed.timeout(_bound);

      await _expectObject(b, 'k', _bytes(30, 3), 'b');
      await _expectNoTemps(disk);
    });

    // The writes below carry no metadata, so the only visible step of a
    // commit is the rename of the body, and the other instance's check outside
    // the lock still passes while it waits.
    test('an ifAbsent write that waits for the stripe fails when the commit '
        'ahead of it creates the key: the check is under the lock', () async {
      final held = disk.holdNextRename(_bodyTempRename);
      final writeA = a.write(
        'k',
        _bytes(20, 2),
        const WriteOptions(ifAbsent: true),
      );
      await held.reached.timeout(_bound);
      Object? failure;
      final writeB = b
          .write('k', _bytes(30, 3), const WriteOptions(ifAbsent: true))
          .then<void>((_) {}, onError: (Object e) => failure = e);
      await Future<void>.delayed(_settle);
      expect(failure, isNull, reason: 'B waits for the stripe A holds');

      held.release();
      await Future.wait([writeA, writeB]).timeout(_bound);

      expect(failure, isA<PreconditionFailedError>());
      expect(await b.read('k'), _bytes(20, 2));
      await _expectNoTemps(disk);
    });

    test(
      'an ifMatch write that waits for the stripe fails when the commit '
      'ahead of it changes the object: the check is under the lock',
      () async {
        await a.write('k', _bytes(10, 1));
        final version = (await a.head('k'))!.version!;
        final held = disk.holdNextRename(_bodyTempRename);
        final writeA = a.write(
          'k',
          _bytes(20, 2),
          WriteOptions(ifMatch: version),
        );
        await held.reached.timeout(_bound);
        Object? failure;
        final writeB = b
            .write('k', _bytes(30, 3), WriteOptions(ifMatch: version))
            .then<void>((_) {}, onError: (Object e) => failure = e);
        await Future<void>.delayed(_settle);
        expect(failure, isNull, reason: 'B waits for the stripe A holds');

        held.release();
        await Future.wait([writeA, writeB]).timeout(_bound);

        expect(failure, isA<PreconditionFailedError>());
        expect((failure! as PreconditionFailedError).expected, version);
        expect(
          (failure! as PreconditionFailedError).actual,
          (await a.head('k'))!.version,
        );
        expect(await b.read('k'), _bytes(20, 2));
        await _expectNoTemps(disk);
      },
    );

    test('an ifMatch delete that waits for the stripe fails when the commit '
        'ahead of it changes the metadata, and the object stays', () async {
      await a.write('k', _bytes(10, 1), _by('first'));
      final version = (await a.head('k'))!.version!;
      final held = disk.holdNextRename(_sidecarRename);
      final changeA = a.updateMetadata(
        'k',
        contentType: 'type/a',
        metadata: const {'writer': 'a'},
        ifMatch: version,
      );
      await held.reached.timeout(_bound);
      Object? failure;
      final deleteB = b
          .delete('k', ifMatch: version)
          .then<void>((_) {}, onError: (Object e) => failure = e);
      await Future<void>.delayed(_settle);
      expect(failure, isNull, reason: 'B waits for the stripe A holds');

      held.release();
      await Future.wait([changeA, deleteB]).timeout(_bound);

      expect(failure, isA<PreconditionFailedError>());
      await _expectObject(a, 'k', _bytes(10, 1), 'a');
    });

    test('an ifMatch metadata change that waits for the stripe fails when '
        'the delete ahead of it removes the object, with no actual '
        'version', () async {
      await a.write('k', _bytes(10, 1), _by('first'));
      final version = (await a.head('k'))!.version!;
      final held = disk.holdNextDelete();
      final deleteA = a.delete('k', ifMatch: version);
      await held.reached.timeout(_bound);
      Object? failure;
      final changeB = b
          .updateMetadata('k', metadata: const {'x': 'y'}, ifMatch: version)
          .then<void>((_) {}, onError: (Object e) => failure = e);
      await Future<void>.delayed(_settle);
      expect(failure, isNull, reason: 'B waits for the stripe A holds');

      held.release();
      await Future.wait([deleteA, changeB]).timeout(_bound);

      expect(failure, isA<PreconditionFailedError>());
      expect((failure! as PreconditionFailedError).actual, isNull);
      expect(await a.head('k'), isNull);
    });
  });
}

void _clock() {
  group('a failed condition', () {
    test('takes no time from the clock, counts no commit and makes no '
        'stored-bytes report', () async {
      final disk = HoldingDisk();
      final a = FileSystemBackend('/store', os: disk);
      final b = FileSystemBackend('/store', os: disk);
      await a.write('k', _bytes(10, 1));
      final version = (await a.head('k'))!.version!;
      final reports = <Object>[];
      final stop = b.capabilities.storedBytes!.listen(reports.add);
      addTearDown(stop);
      final before = await b.readClock();

      // Fails early, outside the lock.
      await expectLater(
        b.write('k', _bytes(5, 2), _by('b', ifAbsent: true)),
        throwsA(isA<PreconditionFailedError>()),
      );
      await expectLater(
        b.delete('k', ifMatch: 'x-y'),
        throwsA(isA<PreconditionFailedError>()),
      );
      await expectLater(
        b.updateMetadata('k', metadata: const {'a': 'b'}, ifMatch: 'x-y'),
        throwsA(isA<PreconditionFailedError>()),
      );
      // Fails under the lock: A commits first, B's check comes after.
      final held = disk.holdNextRename(_bodyTempRename);
      final writeA = a.write(
        'k',
        _bytes(20, 2),
        WriteOptions(ifMatch: version),
      );
      await held.reached.timeout(_bound);
      final writeB = expectLater(
        b.write('k', _bytes(30, 3), WriteOptions(ifMatch: version)),
        throwsA(isA<PreconditionFailedError>()),
      );
      await Future<void>.delayed(_settle);
      held.release();
      await Future.wait([writeA, writeB]).timeout(_bound);

      final after = await b.readClock();
      expect(after.commits, before.commits + 1, reason: 'only A committed');
      expect(after.last, (await a.head('k'))!.lastModified);
      expect(reports, isEmpty, reason: 'B changed nothing');
    });

    test(
      'through a bucket whose folder is missing: ifAbsent writes, '
      'ifMatch fails with no actual version, and no folder is made',
      () async {
        final disk = VolatileFileSystem();
        final backend = FileSystemBackend('/store', os: disk);

        await expectLater(
          backend.write('k', _bytes(5, 1), _by('a', ifMatch: 'x-y')),
          throwsA(
            isA<PreconditionFailedError>().having(
              (e) => e.actual,
              'actual',
              isNull,
            ),
          ),
        );
        await expectLater(
          backend.delete('k', ifMatch: 'x-y'),
          throwsA(isA<PreconditionFailedError>()),
        );
        await expectLater(
          backend.updateMetadata('k', metadata: const {}, ifMatch: 'x-y'),
          throwsA(isA<PreconditionFailedError>()),
        );
        expect(await disk.folderExists('/store'), isFalse);

        await backend.write('k', _bytes(5, 1), _by('a', ifAbsent: true));
        await _expectObject(backend, 'k', _bytes(5, 1), 'a');
      },
    );
  });
}

void _versions() {
  group('versions', () {
    test('are pairwise different over a thousand rounds of write, delete and '
        'write on one key while the clock is frozen', () async {
      final disk = VolatileFileSystem(now: () => DateTime.utc(2026));
      final backend = FileSystemBackend('/store', os: disk);
      final seen = <String>{};
      for (var i = 0; i < 1000; i++) {
        await backend.write('k', _bytes(10, i));
        seen.add((await backend.head('k'))!.version!);
        await backend.delete('k');
        await backend.write('k', _bytes(10, i), _by('w'));
        seen.add((await backend.head('k'))!.version!);
      }
      expect(seen, hasLength(2000));
    });

    test('of an object with no metadata return when metadata is set and '
        'cleared again, and the object is the same one', () async {
      final disk = VolatileFileSystem();
      final backend = FileSystemBackend('/store', os: disk);
      await backend.write('k', _bytes(10, 7));
      final first = (await backend.head('k'))!;
      final firstFiles = await _filesUnder(disk, '/store');

      await backend.updateMetadata(
        'k',
        contentType: 'type/a',
        metadata: const {'x': '1'},
      );
      final given = (await backend.head('k'))!;
      await backend.updateMetadata('k');
      final cleared = (await backend.head('k'))!;

      expect(given.version, isNot(first.version));
      expect(cleared.version, first.version);
      expect(cleared.size, first.size);
      expect(cleared.contentType, first.contentType);
      expect(cleared.metadata, first.metadata);
      expect(cleared.lastModified, first.lastModified);
      expect(cleared.encrypted, first.encrypted);
      expect(await backend.read('k'), _bytes(10, 7));
      expect(await _filesUnder(disk, '/store'), firstFiles);
    });

    test('of a key a move lands on differ from every version it had, and '
        'an ifMatch with an old one fails', () async {
      final disk = VolatileFileSystem(now: () => DateTime.utc(2026));
      final backend = FileSystemBackend('/store', os: disk);
      final had = <String>{};
      Future<String> versionOf(String key) async =>
          (await backend.head(key))!.version!;

      await backend.write('k', _bytes(10, 1), _by('k1'));
      had.add(await versionOf('k'));
      await backend.write('k', _bytes(10, 1));
      had.add(await versionOf('k'));
      await backend.delete('k');
      for (final (source, options) in [
        ('plain', const WriteOptions()),
        ('with-metadata', _by('moved')),
      ]) {
        await backend.write(source, _bytes(10, 1), options);
        await backend.move(source, 'k');
        final landed = await versionOf('k');
        expect(had, isNot(contains(landed)), reason: 'after moving $source');
        for (final old in had) {
          await expectLater(
            backend.write('k', _bytes(3, 9), WriteOptions(ifMatch: old)),
            throwsA(isA<PreconditionFailedError>()),
          );
        }
        had.add(landed);
      }
    });
  });
}

void _model() {
  group('versions against a model', () {
    for (final seed in [11, 12, 13]) {
      test('over 2000 random steps and 6 keys (seed $seed)', () async {
        printOnFailure('conditions model seed $seed');
        await _runModel(seed);
      });
    }
  });
}

/// What the model knows of an object: the id of the commit that wrote its body
/// and the id of the commit that wrote its metadata file, zero for none.
typedef _State = ({int body, int sidecar});

Future<void> _runModel(int seed) async {
  final random = Random(seed);
  final disk = VolatileFileSystem(now: () => DateTime.utc(2026));
  final backend = FileSystemBackend('/store', os: disk);
  const keys = ['k0', 'k1', 'k2', 'k3', 'k4', 'k5'];
  var ids = 0;
  final state = <String, _State>{};
  final content =
      <String, ({Uint8List bytes, String? type, Map<String, String> meta})>{};
  final versionOf = <String, _State>{};
  final stateOf = <_State, String>{};

  ({String? type, Map<String, String> meta}) randomMeta() {
    if (random.nextInt(3) == 0) return (type: null, meta: const {});
    return (
      type: random.nextBool() ? 'type/${random.nextInt(3)}' : null,
      meta: {
        for (var i = 0; i < random.nextInt(3); i++)
          'n${random.nextInt(3)}': 'v${random.nextInt(5)}',
      },
    );
  }

  bool hasMeta(({String? type, Map<String, String> meta}) m) =>
      m.type != null || m.meta.isNotEmpty;

  Future<void> observe(String key) async {
    final info = await backend.head(key);
    final model = state[key];
    if (model == null) {
      expect(info, isNull, reason: '$key is absent in the model');
      return;
    }
    expect(info, isNotNull, reason: '$key is present in the model');
    final version = info!.version!;
    expect(
      versionOf.putIfAbsent(version, () => model),
      model,
      reason: 'version $version names one state',
    );
    expect(
      stateOf.putIfAbsent(model, () => version),
      version,
      reason: 'state $model has one version',
    );
    final held = content[key]!;
    expect(info.contentType, held.type);
    expect(info.metadata, held.meta);
    expect(await backend.read(key), held.bytes);
  }

  Future<void> expectFailure(Future<void> call) =>
      expectLater(call, throwsA(isA<PreconditionFailedError>()));

  for (var step = 0; step < 2000; step++) {
    final key = keys[random.nextInt(keys.length)];
    final held = state[key];
    final meta = randomMeta();
    final bytes = _bytes(1 + random.nextInt(30), random.nextInt(256));
    final options = WriteOptions(contentType: meta.type, metadata: meta.meta);
    // A version asked for: the key's own, or one seen on any key.
    final seen = stateOf.values.toList();
    final askedVersion = random.nextInt(3) == 0 && seen.isNotEmpty
        ? seen[random.nextInt(seen.length)]
        : stateOf[held];
    final holds =
        askedVersion != null && held != null && versionOf[askedVersion] == held;

    switch (random.nextInt(8)) {
      case 0:
        await backend.write(key, bytes, options);
        final id = ++ids;
        state[key] = (body: id, sidecar: hasMeta(meta) ? id : 0);
        content[key] = (bytes: bytes, type: meta.type, meta: meta.meta);
      case 1:
        final write = backend.write(
          key,
          bytes,
          WriteOptions(
            contentType: meta.type,
            metadata: meta.meta,
            ifAbsent: true,
          ),
        );
        if (held != null) {
          await expectFailure(write);
        } else {
          await write;
          final id = ++ids;
          state[key] = (body: id, sidecar: hasMeta(meta) ? id : 0);
          content[key] = (bytes: bytes, type: meta.type, meta: meta.meta);
        }
      case 2:
        final write = backend.write(
          key,
          bytes,
          WriteOptions(
            contentType: meta.type,
            metadata: meta.meta,
            ifMatch: askedVersion ?? 'x-y',
          ),
        );
        if (holds) {
          await write;
          final id = ++ids;
          state[key] = (body: id, sidecar: hasMeta(meta) ? id : 0);
          content[key] = (bytes: bytes, type: meta.type, meta: meta.meta);
        } else {
          await expectFailure(write);
        }
      case 3:
        await backend.delete(key);
        state.remove(key);
        content.remove(key);
      case 4:
        final delete = backend.delete(key, ifMatch: askedVersion ?? 'x-y');
        if (holds) {
          await delete;
          state.remove(key);
          content.remove(key);
        } else {
          await expectFailure(delete);
        }
      case 5:
        if (held == null) break;
        await backend.updateMetadata(
          key,
          contentType: meta.type,
          metadata: meta.meta,
        );
        if (hasMeta(meta)) {
          state[key] = (body: held.body, sidecar: ++ids);
        } else if (held.sidecar != 0) {
          state[key] = (body: held.body, sidecar: 0);
        }
        content[key] = (
          bytes: content[key]!.bytes,
          type: meta.type,
          meta: meta.meta,
        );
      case 6:
        final update = backend.updateMetadata(
          key,
          contentType: meta.type,
          metadata: meta.meta,
          ifMatch: askedVersion ?? 'x-y',
        );
        if (!holds) {
          await expectFailure(update);
          break;
        }
        await update;
        if (hasMeta(meta)) {
          state[key] = (body: held.body, sidecar: ++ids);
        } else if (held.sidecar != 0) {
          state[key] = (body: held.body, sidecar: 0);
        }
        content[key] = (
          bytes: content[key]!.bytes,
          type: meta.type,
          meta: meta.meta,
        );
      case 7:
        final to = keys[random.nextInt(keys.length)];
        if (held == null || to == key) break;
        await backend.move(key, to);
        final moved = content.remove(key)!;
        state.remove(key);
        state[to] = (
          body: held.body,
          sidecar: moved.type != null || moved.meta.isNotEmpty ? ++ids : 0,
        );
        content[to] = moved;
    }
    for (final each in keys) {
      await observe(each);
    }
  }
}
