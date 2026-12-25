// vm-only: opens file system backends over a VolatileFileSystem.
/// No act of the file system store at `relaxed`, and no "copy, then retire the
/// source" over it, loses an object to a power cut on a disk whose flush is a
/// barrier: in every state the barriers allow, a body is whole at one place or
/// the other, with the metadata it was written with.
///
/// Each case pins how many states it opened, so a change that makes the
/// enumeration empty, or an act that flushes less, is seen.
library;

import 'dart:io' show FileSystemException;
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart';
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart'
    show fileSystemBackendWithSeams;
import 'package:cellar/src/decorators/chunked_upgrade/chunked_backend_upgrade.dart'
    show chunkedBackendUpgradeDrained;
import 'package:test/test.dart';

import '../../harness/fake_encryptor.dart';
import '../../harness/name_change_states.dart';
import '../../harness/timeouts.dart';
import '../../harness/volatile_file_system.dart';

/// One object as a caller wrote it: its body and the value of its metadata
/// name `n`, or null for none.
typedef _Object = ({Uint8List body, String? n});

Uint8List _bytes(int length, int seed) => Uint8List.fromList([
  for (var i = 0; i < length; i++) (i * 7 + seed) & 0xff,
]);

final _Object _new = (body: _bytes(9000, 1), n: '1');
final _Object _old = (body: _bytes(500, 2), n: '0');

_Object _bare(_Object object) => (body: object.body, n: null);

WriteOptions _options(_Object object) =>
    WriteOptions(metadata: {if (object.n != null) 'n': object.n!});

StorageBackend _open(VolatileFileSystem disk, String folder) =>
    fileSystemBackendWithSeams(folder, os: disk);

Future<void> _put(StorageBackend store, String key, _Object object) =>
    store.write(key, object.body, _options(object));

/// Null when one of [places] holds one of [allowed] whole, or when [mayBeGone]
/// and none holds anything.
Future<Loss?> _check(
  List<(StorageBackend, String)> places,
  List<_Object> allowed, {
  bool mayBeGone = false,
}) async {
  var held = false;
  var body = false;
  for (final (store, key) in places) {
    try {
      final got = await store.read(key);
      held = true;
      final n = (await store.head(key))?.metadata['n'];
      for (final object in allowed) {
        if ('$got' != '${object.body}') continue;
        body = true;
        if (n == object.n) return null;
      }
    } on ObjectNotFoundError {
      // Another place may hold it.
    } on StorageError {
      held = true;
    }
  }
  if (!held && mayBeGone) return null;
  return body ? Loss.metadata : Loss.body;
}

/// Writes [_new] under [key] as the chunked layout of 1.0.0 kept it.
Future<void> _writeOldLayout(StorageBackend old, String key) async {
  await old.write('${key}__g0__c0', _new.body);
  await old.write(
    '${key}__manifest',
    Uint8List(0),
    WriteOptions(
      metadata: {
        'n': '1',
        'generation': '0',
        'chunkCount': '1',
        'totalSize': '${_new.body.length}',
      },
    ),
  );
}

ChunkedBackendUpgrade _upgrade(StorageBackend store) =>
    ChunkedBackendUpgrade(oldStore: store, current: store);

/// The upgrade over [disk], drained as far as the store lets it.
Future<ChunkedBackendUpgrade> _drained(VolatileFileSystem disk) async {
  final upgrade = _upgrade(_open(disk, '/a'));
  try {
    await chunkedBackendUpgradeDrained(upgrade);
  } on StorageError {
    // The read of the caller says what is left.
  }
  return upgrade;
}

/// A backend with no mover, so that a move copies and then deletes.
final class _WithoutMover extends ForwardingBackend {
  _WithoutMover(super.inner);

  @override
  BackendCapabilities get capabilities => _capabilities;

  late final BackendCapabilities _capabilities = BackendCapabilities(
    encryption: inner.capabilities.encryption,
    volumes: null,
    mover: null,
    storedBytes: null,
    conditions: inner.capabilities.conditions,
    otherWriters: null,
    verifier: null,
    materializer: null,
    persistence: null,
    leftovers: null,
    ageStamps: inner.capabilities.ageStamps,
    clearer: null,
    keyLocks: null,
    storeAccess: null,
  );
}

/// Another encryption key for every storage key, so that a move re-encrypts.
final class _KeyPerObject implements EncryptionKeyResolver {
  const _KeyPerObject();

  @override
  Future<Object?> resolveKey(String storageKey) async => 'key of $storageKey';

  @override
  void clearCache() {}
}

StorageBackend _encrypted(VolatileFileSystem disk) => EncryptedBackend(
  inner: _open(disk, '/a'),
  encryptor: FakeEncryptor(),
  keyResolver: const _KeyPerObject(),
);

/// A disk on which the flush of a commit's folder between its two renames does
/// not happen: the first flush of folders alone, outside `.cellar`, after
/// [armed] is set.
final class _SkipsFlushBetweenRenames extends VolatileFileSystem {
  _SkipsFlushBetweenRenames() : super(flushModel: FlushModel.barrier);

  bool armed = false;

  @override
  Future<void> flush({
    required List<String> files,
    required List<String> folders,
    required Durability level,
  }) async {
    if (armed &&
        files.isEmpty &&
        folders.any((folder) => !folder.contains('/.cellar'))) {
      armed = false;
      return;
    }
    await super.flush(files: files, folders: folders, level: level);
  }
}

/// A disk that orders names as Windows documents it: no flush of a folder, a
/// rename that is on the disk when it returns, and a plain delete that is not. A
/// file is deleted as the Windows port deletes it: renamed to a tombstone
/// first, and in place where that rename is refused, by a written-through call
/// or, where [takesPosixDelete] is false, by a plain delete.
final class _WindowsNames extends VolatileFileSystem {
  _WindowsNames({this.takesPosixDelete = true});

  final bool takesPosixDelete;

  final Set<String> refusesTombstone = {};

  @override
  Future<void> flush({
    required List<String> files,
    required List<String> folders,
    required Durability level,
  }) => super.flush(files: files, folders: const [], level: level);

  @override
  Future<void> renameOver(String fromPath, String toPath) async {
    await super.renameOver(fromPath, toPath);
    writeThrough(toPath);
  }

  @override
  Future<void> deleteFile(String path) async {
    if (!await fileExists(path)) return super.deleteFile(path);
    if (refusesTombstone.contains(path)) {
      await super.deleteFile(path);
      if (takesPosixDelete) writeThrough(path);
      return;
    }
    final tombstone = '$path.tombstone';
    await renameOver(path, tombstone);
    await super.deleteFile(tombstone);
  }
}

void registerFileSystemOrderTests() {
  /// Runs one case on a barrier disk with a bucket `/a` that is in use.
  void order(
    String name, {
    required int states,
    required Future<void> Function(VolatileFileSystem disk) arrange,
    required Future<void> Function(VolatileFileSystem disk) act,
    required Future<Loss?> Function(VolatileFileSystem disk) lost,
    bool Function(String folder)? relevant,
  }) => test(name, () async {
    final disk = VolatileFileSystem(flushModel: FlushModel.barrier);
    await _open(disk, '/a').write('other', Uint8List(1));
    await arrange(disk);
    expect(
      await enumerateNameChanges(
        disk,
        act: () => act(disk),
        lost: lost,
        relevant: relevant,
      ),
      (states: states, bodies: 0, metadata: 0),
    );
  }, timeout: t(10));

  group('a power cut on a barrier disk', () {
    final writes = <String, Future<void> Function(StorageBackend, _Object)>{
      'write': (store, object) => _put(store, 'k', object),
      'writeStream': (store, object) =>
          store.writeStream('k', Stream.value(object.body), _options(object)),
      'copy': (store, object) => store.copy('src', 'k'),
    };
    for (final MapEntry(key: name, value: act) in writes.entries) {
      for (final over in [false, true]) {
        for (final metadata in [true, false]) {
          final next = metadata ? _new : _bare(_new);
          final before = metadata ? _old : _bare(_old);
          order(
            '$name ${over ? 'over an object' : 'to a new key'}, '
            '${metadata ? 'metadata' : 'no metadata'}',
            states: 9,
            arrange: (disk) async {
              final store = _open(disk, '/a');
              if (name == 'copy') await _put(store, 'src', next);
              if (over) await _put(store, 'k', before);
            },
            act: (disk) => act(_open(disk, '/a'), next),
            lost: (disk) => _check(
              [(_open(disk, '/a'), 'k')],
              [next, if (over) before],
              mayBeGone: !over,
            ),
          );
        }
      }
    }

    order(
      'replaceMetadata',
      states: 4,
      arrange: (disk) => _put(_open(disk, '/a'), 'k', _old),
      act: (disk) =>
          _open(disk, '/a').replaceMetadata('k', metadata: {'n': '1'}),
      lost: (disk) =>
          _check([(_open(disk, '/a'), 'k')], [_old, (body: _old.body, n: '1')]),
    );

    order(
      'delete',
      states: 3,
      arrange: (disk) => _put(_open(disk, '/a'), 'k', _old),
      act: (disk) => _open(disk, '/a').delete('k'),
      lost: (disk) =>
          _check([(_open(disk, '/a'), 'k')], [_old], mayBeGone: true),
    );

    for (final (from, to, states) in [('k', 'l', 6), ('x/k', 'y/l', 7)]) {
      order(
        'mover.move $from to $to',
        states: states,
        arrange: (disk) async {
          final store = _open(disk, '/a');
          await _put(store, from, _new);
          await store.write('y/other', Uint8List(1));
        },
        act: (disk) => _open(disk, '/a').capabilities.mover!.move(from, to),
        lost: (disk) {
          final store = _open(disk, '/a');
          return _check([(store, to), (store, from)], [_new]);
        },
      );
    }

    order(
      'Cellar.move across buckets of one device',
      states: 11,
      arrange: (disk) async {
        await _put(_open(disk, '/a'), 'k', _new);
        await _open(disk, '/b').write('other', Uint8List(1));
      },
      act: (disk) async {
        final cellar = Cellar.withBackends({
          'a': _open(disk, '/a'),
          'b': _open(disk, '/b'),
        }, defaultBucket: 'a');
        await cellar.open();
        await cellar.move('k', 'k', bucket: 'a', toBucket: 'b');
      },
      lost: (disk) =>
          _check([(_open(disk, '/b'), 'k'), (_open(disk, '/a'), 'k')], [_new]),
    );

    order(
      'a chunk upgrade in one store',
      states: 16,
      arrange: (disk) => _writeOldLayout(_open(disk, '/a'), 'k'),
      act: (disk) => chunkedBackendUpgradeDrained(_upgrade(_open(disk, '/a'))),
      lost: (disk) async => _check([(await _drained(disk), 'k')], [_new]),
    );

    order(
      'a write over a key of the old chunk layout',
      states: 16,
      arrange: (disk) => _writeOldLayout(_open(disk, '/a'), 'k'),
      act: (disk) => _put(_upgrade(_open(disk, '/a')), 'k', _old),
      lost: (disk) async => _check([(await _drained(disk), 'k')], [_new, _old]),
    );

    order(
      'a move that re-encrypts',
      states: 11,
      arrange: (disk) => _put(_encrypted(disk), 'k', _new),
      act: (disk) => _encrypted(disk).capabilities.mover!.move('k', 'l'),
      lost: (disk) {
        final store = _encrypted(disk);
        return _check([(store, 'l'), (store, 'k')], [_new]);
      },
    );

    Future<Cellar> plain(VolatileFileSystem disk) async {
      final cellar = Cellar.withBackends({
        'a': _WithoutMover(_open(disk, '/a')),
      }, defaultBucket: 'a');
      await cellar.open();
      return cellar;
    }

    order(
      'a move with no mover',
      states: 14,
      arrange: (disk) => _put(_open(disk, '/a'), 'k', _new),
      act: (disk) async => (await plain(disk)).move('k', 'l'),
      lost: (disk) {
        final store = _open(disk, '/a');
        return _check([(store, 'l'), (store, 'k')], [_new]);
      },
    );

    order(
      'a movePrefix of two objects with no mover',
      states: 27,
      arrange: (disk) async {
        final store = _open(disk, '/a');
        await _put(store, 'x/k1', _new);
        await _put(store, 'x/k2', _old);
        await store.write('y/other', Uint8List(1));
      },
      act: (disk) async => (await plain(disk)).movePrefix('x/', 'y/'),
      lost: (disk) async {
        final store = _open(disk, '/a');
        return await _check([(store, 'y/k1'), (store, 'x/k1')], [_new]) ??
            await _check([(store, 'y/k2'), (store, 'x/k2')], [_old]);
      },
    );

    order(
      'the delete of a volume',
      states: 10,
      relevant: (folder) =>
          folder.contains('/.cellar/volumes') ||
          folder.contains('/.cellar/trash'),
      arrange: (disk) async {
        final host = _open(disk, '/a').capabilities.volumes!;
        final volume = await host.create('v') as VolumeDirectory;
        await disk.writeFile('${volume.path}/one', _old.body);
        await disk.writeFile('${volume.path}/two', _new.body);
      },
      act: (disk) => _open(disk, '/a').capabilities.volumes!.delete('v'),
      lost: (disk) async {
        final host = _open(disk, '/a').capabilities.volumes!;
        if ((await host.keys('')).isEmpty) return null;
        final volume = await host.create('v') as VolumeDirectory;
        for (final (name, body) in [('one', _old.body), ('two', _new.body)]) {
          try {
            if ('${await disk.readFile('${volume.path}/$name')}' != '$body') {
              return Loss.body;
            }
          } on FileSystemException {
            return Loss.body;
          }
        }
        return null;
      },
    );

    test('the model bites: a commit without the folder flush between its two '
        'renames loses the metadata, and only then', () async {
      for (final skips in [false, true]) {
        final disk = _SkipsFlushBetweenRenames();
        final store = _open(disk, '/a');
        await _put(store, 'k', _old);
        disk.armed = skips;
        final counted = await enumerateNameChanges(
          disk,
          act: () => _put(store, 'k', _new),
          lost: (state) => _check([(_open(state, '/a'), 'k')], [_new, _old]),
        );
        expect(disk.armed, isFalse, reason: 'the flush was met');
        expect(counted.bodies, 0);
        expect(counted.metadata, skips ? greaterThan(0) : 0);
      }
    });
  });

  group('a power cut on a disk that orders names as Windows does', () {
    Future<NameChangeStates> deleteOn(_WindowsNames disk) async {
      final store = _open(disk, '/a');
      await _put(store, 'k', _old);
      return enumerateNameChanges(
        disk,
        act: () => store.delete('k'),
        lost: (state) =>
            _check([(_open(state, '/a'), 'k')], [_old], mayBeGone: true),
      );
    }

    test('a delete through tombstones loses nothing', () async {
      final counted = await deleteOn(_WindowsNames());
      expect(counted, (states: 4, bodies: 0, metadata: 0));
    });

    test('a delete in place, where the tombstone of the body is refused, loses '
        'nothing', () async {
      final counted = await deleteOn(
        _WindowsNames()..refusesTombstone.add('/a/k'),
      );
      expect(counted, (states: 2, bodies: 0, metadata: 0));
    });

    test('a plain delete in place, on a volume that takes no POSIX delete '
        '(FAT, a network share), can keep the body without its metadata: '
        'Durability gives such a volume no promise', () async {
      final counted = await deleteOn(
        _WindowsNames(takesPosixDelete: false)..refusesTombstone.add('/a/k'),
      );
      expect(counted, (states: 4, bodies: 0, metadata: 2));
    });
  });
}
