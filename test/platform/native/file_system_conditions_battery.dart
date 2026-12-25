/// Conditional changes on the filesystem: the battery every stack runs, over
/// the stacks a filesystem bucket is built into, and the cases only a store
/// with files, locks and a clock can have.
library;

import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:cellar/backend.dart'
    show
        BackendCapabilities,
        CapabilityMissingError,
        EncryptedBackend,
        ObjectNotFoundError,
        ForwardingBackend,
        ObjectInfo,
        PreconditionFailedError,
        StorageBackend,
        StorageScope,
        WriteError,
        WriteOptions;
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:cellar/src/backends/file_system/os/current_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/foundation/event_loop/event_loop.dart';
import 'package:test/test.dart';

import '../../batteries/conditions_battery.dart';
import '../../harness/fake_encryptor.dart';
import '../../harness/holding_disk.dart';
import '../../harness/step_log.dart';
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
        // A failed delete is ignored: the folder is left in the temp area.
      }
    });

    ConditionsStack onDisk({StorageWrap? wrap}) {
      final root = '${tempRoot.path}/${counter++}';
      final backend = FileSystemBackend(root);
      return ConditionsStack(
        stack: wrap == null ? backend : wrap(backend),
        files: () => _filesUnder(currentFileSystemOs(), root),
        dispose: null,
      );
    }

    ConditionsStack onVolatile({StorageWrap? wrap}) {
      final os = VolatileFileSystem();
      final root = '/volatile/${counter++}';
      final backend = fileSystemBackendWithSeams(root, os: os);
      return ConditionsStack(
        stack: wrap == null ? backend : wrap(backend),
        files: () => _filesUnder(os, root),
        dispose: null,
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
    _twoInstances();
    _clock();
    _etags();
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
      final backend = fileSystemBackendWithSeams(
        '/store',
        os: VolatileFileSystem(),
      );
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
      final a = fileSystemBackendWithSeams('/store', os: disk);
      final b = fileSystemBackendWithSeams('/store', os: disk);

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
      final backend = fileSystemBackendWithSeams(
        '/store',
        os: VolatileFileSystem(),
      );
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

    test('with a stale etag it fails and leaves the metadata as it '
        'was', () async {
      final backend = fileSystemBackendWithSeams(
        '/store',
        os: VolatileFileSystem(),
      );
      final scope = StorageScope(backend, keyPrefix: 'u');
      await scope.write(
        'k',
        _bytes(10, 1),
        const WriteOptions(metadata: {'keep': 'me'}),
      );
      final stale = (await scope.head('k'))!.etag!;
      await scope.patchMetadata('k', set: {'a': '1'});
      final before = await scope.head('k');

      await expectLater(
        scope.patchMetadata('k', set: {'b': '2'}, ifMatch: stale),
        throwsA(
          isA<PreconditionFailedError>()
              .having((e) => e.key, 'key', 'k')
              .having((e) => e.expected, 'expected', stale)
              .having((e) => e.actual, 'actual', before!.etag),
        ),
      );
      await expectLater(
        scope.patchMetadata('absent', set: {'b': '2'}, ifMatch: stale),
        throwsA(
          isA<PreconditionFailedError>().having((e) => e.actual, 'a', isNull),
        ),
      );
      expect((await scope.head('k'))!.metadata, before.metadata);
      expect((await scope.head('k'))!.etag, before.etag);

      await scope.patchMetadata('k', set: {'b': '2'}, ifMatch: before.etag);
      expect((await scope.head('k'))!.metadata, {
        'keep': 'me',
        'a': '1',
        'b': '2',
      });
    });

    test('a missing object is a ObjectNotFoundError, and an object that keeps '
        'changing a WriteError after sixteen attempts', () async {
      final backend = fileSystemBackendWithSeams(
        '/store',
        os: VolatileFileSystem(),
      );
      await expectLater(
        StorageScope(backend).patchMetadata('absent', set: {'a': '1'}),
        throwsA(isA<ObjectNotFoundError>()),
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

bool _bodyTempWrite(String path) =>
    path.contains(FileSystemBackend.writeTempSuffix) &&
    !path.contains('.meta.json');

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
      a = fileSystemBackendWithSeams('/store', os: disk);
      b = fileSystemBackendWithSeams('/store', os: disk);
    });

    test('an ifMatch write held after its fill fails when the other instance '
        'overwrites the key, and leaves that write whole', () async {
      await a.write('k', _bytes(10, 1), _by('first'));
      final etag = (await a.head('k'))!.etag!;
      final held = disk.holdNextWrite(_bodyTempWrite);
      final writeA = a.write('k', _bytes(20, 2), _by('a', ifMatch: etag));
      await held.reached.boundedStep(_bound, 'the held call reaches its hold');

      await b.write('k', _bytes(30, 3), _by('b'));
      final failed = expectLater(
        writeA,
        throwsA(
          isA<PreconditionFailedError>()
              .having((e) => e.key, 'key', 'k')
              .having((e) => e.expected, 'expected', etag),
        ),
      );
      held.release();
      await failed.boundedStep(_bound, 'the failing call returns');

      await _expectObject(b, 'k', _bytes(30, 3), 'b');
      await _expectNoTemps(disk);
    });

    test('an ifAbsent write held after its fill fails when the other '
        'instance creates the key, and leaves that write whole', () async {
      final held = disk.holdNextWrite(_bodyTempWrite);
      final writeA = a.write('k', _bytes(20, 2), _by('a', ifAbsent: true));
      await held.reached.boundedStep(_bound, 'the held call reaches its hold');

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
      await failed.boundedStep(_bound, 'the failing call returns');

      await _expectObject(b, 'k', _bytes(30, 3), 'b');
      await _expectNoTemps(disk);
    });

    test('a change between the early check and the commit is caught: a '
        'streamed ifMatch write whose stream is still open', () async {
      await a.write('k', _bytes(10, 1), _by('first'));
      final etag = (await a.head('k'))!.etag!;
      final listening = Completer<void>();
      final controller = StreamController<List<int>>(
        onListen: listening.complete,
      );
      final writeA = a.writeStream(
        'k',
        controller.stream,
        _by('a', ifMatch: etag),
      );
      await listening.future.boundedStep(_bound, 'the listener is ready');
      controller.add(_bytes(20, 2));

      await b.write('k', _bytes(30, 3), _by('b'));
      final failed = expectLater(
        writeA,
        throwsA(isA<PreconditionFailedError>()),
      );
      await controller.close();
      await failed.boundedStep(_bound, 'the failing call returns');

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
      await held.reached.boundedStep(_bound, 'the held call reaches its hold');
      Object? failure;
      final writeB = b
          .write('k', _bytes(30, 3), const WriteOptions(ifAbsent: true))
          .then<void>((_) {}, onError: (Object e) => failure = e);
      await eventLoopTurn();
      expect(failure, isNull, reason: 'B waits for the stripe A holds');

      held.release();
      await Future.wait([writeA, writeB])
          .boundedStep(_bound, 'every concurrent call finishes');

      expect(failure, isA<PreconditionFailedError>());
      expect(await b.read('k'), _bytes(20, 2));
      await _expectNoTemps(disk);
    });

    test(
      'an ifMatch write that waits for the stripe fails when the commit '
      'ahead of it changes the object: the check is under the lock',
      () async {
        await a.write('k', _bytes(10, 1));
        final etag = (await a.head('k'))!.etag!;
        final held = disk.holdNextRename(_bodyTempRename);
        final writeA = a.write('k', _bytes(20, 2), WriteOptions(ifMatch: etag));
        await held.reached.boundedStep(
          _bound,
          'the held call reaches its hold',
        );
        Object? failure;
        final writeB = b
            .write('k', _bytes(30, 3), WriteOptions(ifMatch: etag))
            .then<void>((_) {}, onError: (Object e) => failure = e);
        await eventLoopTurn();
        expect(failure, isNull, reason: 'B waits for the stripe A holds');

        held.release();
        await Future.wait([writeA, writeB])
            .boundedStep(_bound, 'every concurrent call finishes');

        expect(failure, isA<PreconditionFailedError>());
        expect((failure! as PreconditionFailedError).expected, etag);
        expect(
          (failure! as PreconditionFailedError).actual,
          (await a.head('k'))!.etag,
        );
        expect(await b.read('k'), _bytes(20, 2));
        await _expectNoTemps(disk);
      },
    );

    test('an ifMatch delete that waits for the stripe fails when the commit '
        'ahead of it changes the metadata, and the object stays', () async {
      await a.write('k', _bytes(10, 1), _by('first'));
      final etag = (await a.head('k'))!.etag!;
      final held = disk.holdNextRename(_sidecarRename);
      final changeA = a.replaceMetadata(
        'k',
        contentType: 'type/a',
        metadata: const {'writer': 'a'},
        ifMatch: etag,
      );
      await held.reached.boundedStep(_bound, 'the held call reaches its hold');
      Object? failure;
      final deleteB = b
          .delete('k', ifMatch: etag)
          .then<void>((_) {}, onError: (Object e) => failure = e);
      await eventLoopTurn();
      expect(failure, isNull, reason: 'B waits for the stripe A holds');

      held.release();
      await Future.wait([changeA, deleteB])
          .boundedStep(_bound, 'every concurrent call finishes');

      expect(failure, isA<PreconditionFailedError>());
      await _expectObject(a, 'k', _bytes(10, 1), 'a');
    });

    test('an ifMatch metadata change that waits for the stripe fails when '
        'the delete ahead of it removes the object, with no actual '
        'etag', () async {
      await a.write('k', _bytes(10, 1), _by('first'));
      final etag = (await a.head('k'))!.etag!;
      final held = disk.holdNextDelete();
      final deleteA = a.delete('k', ifMatch: etag);
      await held.reached.boundedStep(_bound, 'the held call reaches its hold');
      Object? failure;
      final changeB = b
          .replaceMetadata('k', metadata: const {'x': 'y'}, ifMatch: etag)
          .then<void>((_) {}, onError: (Object e) => failure = e);
      await eventLoopTurn();
      expect(failure, isNull, reason: 'B waits for the stripe A holds');

      held.release();
      await Future.wait([deleteA, changeB])
          .boundedStep(_bound, 'every concurrent call finishes');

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
      final a = fileSystemBackendWithSeams('/store', os: disk);
      final b = fileSystemBackendWithSeams('/store', os: disk);
      await a.write('k', _bytes(10, 1));
      final etag = (await a.head('k'))!.etag!;
      final reports = <Object>[];
      final stop = b.capabilities.storedBytes!.listen(reports.add);
      addTearDown(stop);
      final before = await fileSystemBackendReadClock(b);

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
        b.replaceMetadata('k', metadata: const {'a': 'b'}, ifMatch: 'x-y'),
        throwsA(isA<PreconditionFailedError>()),
      );
      // Fails under the lock: A commits first, B's check comes after.
      final held = disk.holdNextRename(_bodyTempRename);
      final writeA = a.write('k', _bytes(20, 2), WriteOptions(ifMatch: etag));
      await held.reached.boundedStep(_bound, 'the held call reaches its hold');
      final writeB = expectLater(
        b.write('k', _bytes(30, 3), WriteOptions(ifMatch: etag)),
        throwsA(isA<PreconditionFailedError>()),
      );
      await eventLoopTurn();
      held.release();
      await Future.wait([writeA, writeB])
          .boundedStep(_bound, 'every concurrent call finishes');

      final after = await fileSystemBackendReadClock(b);
      expect(after, before + 1, reason: 'only A committed');
      expect(reports, isEmpty, reason: 'B changed nothing');
    });

    test('through a bucket whose folder is missing: ifAbsent writes, '
        'ifMatch fails with no actual etag, and no folder is made', () async {
      final disk = VolatileFileSystem();
      final backend = fileSystemBackendWithSeams('/store', os: disk);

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
        backend.replaceMetadata('k', metadata: const {}, ifMatch: 'x-y'),
        throwsA(isA<PreconditionFailedError>()),
      );
      expect(await disk.folderExists('/store'), isFalse);

      await backend.write('k', _bytes(5, 1), _by('a', ifAbsent: true));
      await _expectObject(backend, 'k', _bytes(5, 1), 'a');
    });
  });
}

void _etags() {
  group('etags', () {
    test('are pairwise different over a thousand rounds of write, delete and '
        'write on one key while the clock is frozen', () async {
      final disk = VolatileFileSystem(now: () => DateTime.utc(2026));
      final backend = fileSystemBackendWithSeams('/store', os: disk);
      final seen = <String>{};
      for (var i = 0; i < 1000; i++) {
        await backend.write('k', _bytes(10, i));
        seen.add((await backend.head('k'))!.etag!);
        await backend.delete('k');
        await backend.write('k', _bytes(10, i), _by('w'));
        seen.add((await backend.head('k'))!.etag!);
      }
      expect(seen, hasLength(2000));
    });

    test('a clear gives a new etag, and the etag before the set never comes '
        'back; the object is the same one', () async {
      final disk = VolatileFileSystem();
      final backend = fileSystemBackendWithSeams('/store', os: disk);
      await backend.write('k', _bytes(10, 7));
      final first = (await backend.head('k'))!;
      final firstFiles = await _filesUnder(disk, '/store');

      await backend.replaceMetadata(
        'k',
        contentType: 'type/a',
        metadata: const {'x': '1'},
      );
      final given = (await backend.head('k'))!;
      await backend.replaceMetadata('k');
      final cleared = (await backend.head('k'))!;

      expect(given.etag, isNot(first.etag));
      // Each commit writes a new rev, so the clear's etag is neither the one
      // before the set nor the one the set gave.
      expect(cleared.etag, isNot(first.etag));
      expect(cleared.etag, isNot(given.etag));
      expect(cleared.etag, startsWith('r'));
      expect(cleared.size, first.size);
      expect(cleared.contentType, first.contentType);
      expect(cleared.metadata, first.metadata);
      expect(cleared.lastModified, first.lastModified);
      expect(cleared.encrypted, first.encrypted);
      expect(await backend.read('k'), _bytes(10, 7));
      expect(await _filesUnder(disk, '/store'), firstFiles);
    });

    test('of a key a move lands on differ from every etag it had, and '
        'an ifMatch with an old one fails', () async {
      final disk = VolatileFileSystem(now: () => DateTime.utc(2026));
      final backend = fileSystemBackendWithSeams('/store', os: disk);
      final had = <String>{};
      Future<String> etagOf(String key) async =>
          (await backend.head(key))!.etag!;

      await backend.write('k', _bytes(10, 1), _by('k1'));
      had.add(await etagOf('k'));
      await backend.write('k', _bytes(10, 1));
      had.add(await etagOf('k'));
      await backend.delete('k');
      for (final (source, options) in [
        ('plain', const WriteOptions()),
        ('with-metadata', _by('moved')),
      ]) {
        await backend.write(source, _bytes(10, 1), options);
        await backend.move(source, 'k');
        final landed = await etagOf('k');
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
  group('etags against a model', () {
    for (final seed in [11, 12, 13]) {
      test('over 2000 random steps and 6 keys (seed $seed)', () async {
        printOnFailure('conditions model seed $seed');
        await _runModel(seed);
      });
    }
  });
}

/// What the model knows of an object: the id of the commit that wrote its body
/// and the id of the commit that wrote its sidecar. Every commit writes a new
/// sidecar, rev and all, so a state is one commit's pair of ids.
typedef _State = ({int body, int sidecar});

Future<void> _runModel(int seed) async {
  final random = Random(seed);
  final disk = VolatileFileSystem(now: () => DateTime.utc(2026));
  final backend = fileSystemBackendWithSeams('/store', os: disk);
  const keys = ['k0', 'k1', 'k2', 'k3', 'k4', 'k5'];
  var ids = 0;
  final state = <String, _State>{};
  final content =
      <String, ({Uint8List bytes, String? type, Map<String, String> meta})>{};
  final etagOf = <String, _State>{};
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

  Future<void> observe(String key) async {
    final info = await backend.head(key);
    final model = state[key];
    if (model == null) {
      expect(info, isNull, reason: '$key is absent in the model');
      return;
    }
    expect(info, isNotNull, reason: '$key is present in the model');
    final etag = info!.etag!;
    expect(
      etagOf.putIfAbsent(etag, () => model),
      model,
      reason: 'etag $etag names one state',
    );
    expect(
      stateOf.putIfAbsent(model, () => etag),
      etag,
      reason: 'state $model has one etag',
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
    // An etag asked for: the key's own, or one seen on any key.
    final seen = stateOf.values.toList();
    final askedEtag = random.nextInt(3) == 0 && seen.isNotEmpty
        ? seen[random.nextInt(seen.length)]
        : stateOf[held];
    final holds =
        askedEtag != null && held != null && etagOf[askedEtag] == held;

    switch (random.nextInt(8)) {
      case 0:
        await backend.write(key, bytes, options);
        final id = ++ids;
        state[key] = (body: id, sidecar: id);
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
          state[key] = (body: id, sidecar: id);
          content[key] = (bytes: bytes, type: meta.type, meta: meta.meta);
        }
      case 2:
        final write = backend.write(
          key,
          bytes,
          WriteOptions(
            contentType: meta.type,
            metadata: meta.meta,
            ifMatch: askedEtag ?? 'x-y',
          ),
        );
        if (holds) {
          await write;
          final id = ++ids;
          state[key] = (body: id, sidecar: id);
          content[key] = (bytes: bytes, type: meta.type, meta: meta.meta);
        } else {
          await expectFailure(write);
        }
      case 3:
        await backend.delete(key);
        state.remove(key);
        content.remove(key);
      case 4:
        final delete = backend.delete(key, ifMatch: askedEtag ?? 'x-y');
        if (holds) {
          await delete;
          state.remove(key);
          content.remove(key);
        } else {
          await expectFailure(delete);
        }
      case 5:
        if (held == null) break;
        await backend.replaceMetadata(
          key,
          contentType: meta.type,
          metadata: meta.meta,
        );
        state[key] = (body: held.body, sidecar: ++ids);
        content[key] = (
          bytes: content[key]!.bytes,
          type: meta.type,
          meta: meta.meta,
        );
      case 6:
        final update = backend.replaceMetadata(
          key,
          contentType: meta.type,
          metadata: meta.meta,
          ifMatch: askedEtag ?? 'x-y',
        );
        if (!holds) {
          await expectFailure(update);
          break;
        }
        await update;
        state[key] = (body: held.body, sidecar: ++ids);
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
        state[to] = (body: held.body, sidecar: ++ids);
        content[to] = moved;
    }
    for (final each in keys) {
      await observe(each);
    }
  }
}
