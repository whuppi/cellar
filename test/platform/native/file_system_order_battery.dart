// vm-only: opens file system backends over a VolatileFileSystem.
/// No act of the file system store at `relaxed`, and no "copy, then retire the
/// source" over it, loses an object to a power cut on a disk whose flush is a
/// barrier: in every state the barriers allow, a body is whole at one place or
/// the other, with the metadata it was written with.
///
/// Each case pins how many states it opened, so a change that makes the
/// enumeration empty, or an act that flushes less, is seen.
library;

import 'dart:io' show FileSystemException, Platform;
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart';
import 'package:cellar/src/cellar/locked_backend.dart';
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart'
    show fileSystemBackendWithSeams;
import 'package:cellar/src/backends/file_system/os/current_file_system_os.dart'
    show currentFileSystemOs;
import 'package:cellar/src/decorators/chunked_upgrade/chunked_backend_upgrade.dart'
    show chunkedBackendUpgradeDrained;
import 'package:test/test.dart';

import '../../harness/name_change_states.dart';
import '../../harness/temp_dir.dart';
import '../../harness/test_encryption.dart';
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

StorageBackend _open(
  VolatileFileSystem disk,
  String folder, [
  Durability level = Durability.relaxed,
]) => fileSystemBackendWithSeams(folder, os: disk, durability: level);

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

/// Another wrapping key for every storage key, so that a move seals the content
/// of the object anew.
final class _KeyPerObject implements WrappingKeys {
  const _KeyPerObject();

  @override
  WrappingKey current(ObjectPlace place) {
    final name = place.key.replaceAll('/', '-');
    final bytes = Uint8List(32)..setAll(0, 'key of $name'.codeUnits);
    return WrappingKey(name, bytes);
  }

  @override
  WrappingKey? withId(String id, ObjectPlace place) {
    final own = current(place);
    return own.id == id ? own : null;
  }
}

StorageBackend _encrypted(VolatileFileSystem disk, {required bool oneKey}) =>
    encryptedOver(
      _open(disk, '/a'),
      encryption: testEncryption(
        wrappingKeys: oneKey ? null : const _KeyPerObject(),
      ),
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

/// A disk that claims to keep the order of everything, so that no copy is
/// flushed in full before its source goes.
final class _ClaimsOrder extends VolatileFileSystem {
  _ClaimsOrder() : super(flushModel: FlushModel.barrier);

  @override
  Future<bool> keepsOrder(String first, {required String? then}) async => true;
}

/// An act over a bucket `/a` on one device and stores in `/b` on another.
typedef _TwoDeviceAct = ({
  String name,

  /// The objects that move, each one full flush of the copy's device.
  int moved,

  /// How many states a cut may leave, by level.
  Map<Durability, int> states,

  /// The folders whose changes a cut may lose, or null for all but cellar's
  /// own.
  bool Function(String folder)? relevant,
  Future<void> Function(VolatileFileSystem disk, Durability level) arrange,
  Future<void> Function(VolatileFileSystem disk, Durability level) act,
  Future<Loss?> Function(VolatileFileSystem state, Durability level) lost,
});

/// Whether the file at [path] of [disk] holds [body].
Future<bool> _holds(
  VolatileFileSystem disk,
  String path,
  Uint8List body,
) async =>
    await disk.fileExists(path) && '${await disk.readFile(path)}' == '$body';

/// The worst of [losses].
Loss? _worst(List<Loss?> losses) =>
    losses.contains(Loss.body) ? Loss.body : losses.nonNulls.firstOrNull;

/// The store in [folder], under the encryption layer of the bucket named as the
/// folder is when [encrypted].
StorageBackend _store(
  VolatileFileSystem disk,
  String folder,
  Durability level, {
  required bool encrypted,
}) {
  final raw = _open(disk, folder, level);
  if (!encrypted) return raw;
  return encryptedOver(
    raw,
    bucket: folder.substring(1),
    encryption: testEncryption(wrappingKeys: const _KeyPerObject()),
  );
}

/// A cellar with the bucket `a` at `/a` and the bucket `b` at `/b`.
Future<Cellar> _cellarOfTwo(
  VolatileFileSystem disk,
  Durability level, {
  required bool encrypted,
}) async {
  final cellar = Cellar.withBackends({
    'a': _store(disk, '/a', level, encrypted: encrypted),
    'b': _store(disk, '/b', level, encrypted: encrypted),
  }, defaultBucket: 'a');
  await cellar.open();
  return cellar;
}

/// Whether [keys] are whole in one bucket or the other of [state].
Future<Loss?> _eitherBucket(
  VolatileFileSystem state,
  Durability level,
  List<String> keys, {
  required bool encrypted,
}) async {
  final to = _store(state, '/b', level, encrypted: encrypted);
  final from = _store(state, '/a', level, encrypted: encrypted);
  return _worst([
    for (final key in keys) await _check([(to, key), (from, key)], [_new]),
  ]);
}

/// The upgrade of the old store `/a` into the store `/b`.
ChunkedBackendUpgrade _acrossUpgrade(
  VolatileFileSystem disk,
  Durability level,
) => ChunkedBackendUpgrade(
  oldStore: _open(disk, '/a', level),
  current: _open(disk, '/b', level),
);

Future<ChunkedBackendUpgrade> _acrossDrained(
  VolatileFileSystem disk,
  Durability level,
) async {
  final upgrade = _acrossUpgrade(disk, level);
  try {
    await chunkedBackendUpgradeDrained(upgrade);
  } on StorageError {
    // The read of the caller says what is left.
  }
  return upgrade;
}

final List<_TwoDeviceAct> _twoDeviceActs = [
  for (final encrypted in [false, true])
    for (final (name, keys, relaxed, strict, act) in [
      (
        'Cellar.move',
        ['k'],
        12,
        22,
        (Cellar cellar) => cellar.move('k', 'k', bucket: 'a', toBucket: 'b'),
      ),
      (
        'Cellar.movePrefix of three objects',
        ['p/one', 'p/two', 'p/x/three'],
        134,
        73,
        (Cellar cellar) =>
            cellar.movePrefix('p/', 'p/', bucket: 'a', toBucket: 'b'),
      ),
      (
        'Cellar.moveBucket of three objects',
        ['one', 'p/two', 'three'],
        115,
        72,
        (Cellar cellar) => cellar.moveBucket(
          fromBucket: 'a',
          toBucket: 'b',
          filter: (key) => key != 'other',
        ),
      ),
    ])
      (
        name: '$name${encrypted ? ' of encrypted buckets' : ''}',
        moved: keys.length,
        states: {Durability.relaxed: relaxed, Durability.strict: strict},
        relevant: null,
        arrange: (disk, level) async {
          final cellar = await _cellarOfTwo(disk, level, encrypted: encrypted);
          for (final key in keys) {
            await cellar.write(key, _new.body, metadata: {'n': '1'});
          }
        },
        act: (disk, level) async =>
            act(await _cellarOfTwo(disk, level, encrypted: encrypted)),
        lost: (state, level) =>
            _eitherBucket(state, level, keys, encrypted: encrypted),
      ),
  for (final (count, relaxed, strict) in [(1, 17, 33), (5, 711, 145)])
    (
      name: 'a chunk upgrade of $count from another device',
      moved: count,
      states: {Durability.relaxed: relaxed, Durability.strict: strict},
      relevant: null,
      arrange: (disk, level) async {
        for (var i = 0; i < count; i++) {
          await _writeOldLayout(_open(disk, '/a', level), 'k$i');
        }
      },
      act: (disk, level) =>
          chunkedBackendUpgradeDrained(_acrossUpgrade(disk, level)),
      lost: (state, level) async {
        final upgrade = await _acrossDrained(state, level);
        return _worst([
          for (var i = 0; i < count; i++)
            await _check([(upgrade, 'k$i')], [_new]),
        ]);
      },
    ),
  (
    name: 'a write over a key of an old store on another device',
    moved: 1,
    states: const {Durability.relaxed: 17, Durability.strict: 33},
    relevant: null,
    arrange: (disk, level) => _writeOldLayout(_open(disk, '/a', level), 'k'),
    act: (disk, level) => _put(_acrossUpgrade(disk, level), 'k', _old),
    lost: (state, level) async =>
        _check([(await _acrossDrained(state, level), 'k')], [_new, _old]),
  ),
  (
    name: 'a move out of a chunk upgrade, back to the first device',
    moved: 1,
    states: const {Durability.relaxed: 12, Durability.strict: 22},
    relevant: null,
    arrange: (disk, level) async {
      await _writeOldLayout(_open(disk, '/a', level), 'k');
      await _acrossDrained(disk, level);
      await _open(disk, '/c', level).write('other', Uint8List(1));
    },
    act: (disk, level) async {
      final cellar = Cellar.withBackends({
        'a': _acrossUpgrade(disk, level),
        'c': _open(disk, '/c', level),
      }, defaultBucket: 'a');
      await cellar.open();
      await cellar.move('k', 'k', bucket: 'a', toBucket: 'c');
    },
    lost: (state, level) async => _check(
      [
        (_open(state, '/c', level), 'k'),
        (await _acrossDrained(state, level), 'k'),
      ],
      [_new],
    ),
  ),
  (
    name: 'a volume moved to another device',
    moved: 1,
    states: const {Durability.relaxed: 134, Durability.strict: 144},
    relevant: (folder) =>
        RegExp(r'/\.cellar/(volumes|staging|trash)').hasMatch(folder),
    arrange: (disk, level) async {
      final host = _open(disk, '/a', level).capabilities.volumes!;
      final volume = await host.create('v') as VolumeDirectory;
      await disk.writeFile('${volume.path}/one', _old.body);
      await disk.createFolder('${volume.path}/in');
      await disk.writeFile('${volume.path}/in/two', _new.body);
    },
    act: (disk, level) => _open(disk, '/a', level).capabilities.volumes!.moveTo(
      'v',
      _open(disk, '/b', level).capabilities.volumes!,
      'v',
    ),
    lost: (state, level) async {
      for (final folder in ['/b', '/a']) {
        final host = _open(state, folder, level).capabilities.volumes!;
        if ((await host.keys('')).isEmpty) continue;
        final volume = await host.create('v') as VolumeDirectory;
        if (await _holds(state, '${volume.path}/one', _old.body) &&
            await _holds(state, '${volume.path}/in/two', _new.body)) {
          return null;
        }
      }
      return Loss.body;
    },
  ),
];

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

    // With one wrapping key the move seals the object's data key for the new
    // place and renames the stored body, with the record that holds the new
    // grant: the changes of `mover.move k to l` above, so its states. To a place
    // with another wrapping key it writes the content anew and then deletes the
    // source: more states, and the object is whole in each.
    for (final (name, oneKey, states) in [
      ('a move of an encrypted object', true, 6),
      ('a move that encrypts the content anew', false, 11),
    ]) {
      order(
        name,
        states: states,
        arrange: (disk) => _put(_encrypted(disk, oneKey: oneKey), 'k', _new),
        act: (disk) =>
            _encrypted(disk, oneKey: oneKey).capabilities.mover!.move('k', 'l'),
        lost: (disk) {
          final store = _encrypted(disk, oneKey: oneKey);
          return _check([(store, 'l'), (store, 'k')], [_new]);
        },
      );
    }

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

    // No flush lies between the removals in the trash, so a cut may keep any of
    // the five (the two files, `data`, the marker `made` and the volume's own
    // folder): 32 states. Two more have the volume still in its place, or moved
    // to the trash with its key's folder still there. A volume that holds more
    // names has more states here, and none of them loses a file.
    order(
      'the delete of a volume',
      states: 34,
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

  group('a power cut on two barrier disks', () {
    Future<void> arranged(
      VolatileFileSystem disk,
      _TwoDeviceAct row,
      Durability level,
    ) async {
      await _open(disk, '/a', level).write('other', Uint8List(1));
      await _open(disk, '/b', level).write('other', Uint8List(1));
      await row.arrange(disk, level);
    }

    for (final row in _twoDeviceActs) {
      for (final level in Durability.values) {
        test('${row.name}, ${level.name}', () async {
          final disk = VolatileFileSystem(flushModel: FlushModel.barrier);
          await disk.mount('/b');
          await arranged(disk, row, level);
          final counted = await enumerateNameChanges(
            disk,
            act: () => row.act(disk, level),
            lost: (state) => row.lost(state, level),
            relevant: row.relevant,
          );
          expect(counted, (states: row.states[level]!, bodies: 0, metadata: 0));
        }, timeout: t(30));
      }

      test('${row.name}: one full flush of the device of each copy', () async {
        final disk = VolatileFileSystem(flushModel: FlushModel.barrier);
        await disk.mount('/b');
        await arranged(disk, row, Durability.relaxed);
        var flushes = 0;
        disk.beforeFullFlush = (_) async => flushes++;
        await row.act(disk, Durability.relaxed);
        expect(flushes, row.moved);
      }, timeout: t(10));
    }

    test('Cellar.move between buckets a cellar guards, since it seals others: '
        'one full flush, and no body is lost', () async {
      Future<Cellar> guarded(VolatileFileSystem disk) async {
        final cellar = Cellar.withBackends({
          for (final name in ['a', 'b'])
            name: await LockedBackend.over(
              _open(disk, '/$name', Durability.relaxed),
              bucket: name,
              onNotice: null,
              sealsOthers: true,
            ),
        }, defaultBucket: 'a');
        await cellar.open();
        return cellar;
      }

      final disk = VolatileFileSystem(flushModel: FlushModel.barrier);
      await disk.mount('/b');
      await arranged(disk, _twoDeviceActs.first, Durability.relaxed);
      var flushes = 0;
      final counted = await enumerateNameChanges(
        disk,
        act: () async {
          final cellar = await guarded(disk);
          disk.beforeFullFlush = (_) async => flushes++;
          await cellar.move('k', 'k', bucket: 'a', toBucket: 'b');
          disk.beforeFullFlush = null;
        },
        lost: (state) =>
            _eitherBucket(state, Durability.relaxed, ['k'], encrypted: false),
      );
      expect(
        (bodies: counted.bodies, metadata: counted.metadata, flushes: flushes),
        (bodies: 0, metadata: 0, flushes: 1),
      );
    }, timeout: t(30));

    test(
      'a move between two buckets of one device flushes nothing in full',
      () async {
        final disk = VolatileFileSystem(flushModel: FlushModel.barrier);
        final row = _twoDeviceActs.first;
        await arranged(disk, row, Durability.relaxed);
        disk.beforeFullFlush = (_) async => fail('a full flush');
        await row.act(disk, Durability.relaxed);
      },
      timeout: t(10),
    );

    test(
      'the model bites: without the full flush each act loses a body',
      () async {
        for (final row in _twoDeviceActs) {
          if (row.moved > 1) continue;
          final disk = _ClaimsOrder();
          await disk.mount('/b');
          await arranged(disk, row, Durability.relaxed);
          final counted = await enumerateNameChanges(
            disk,
            act: () => row.act(disk, Durability.relaxed),
            lost: (state) => row.lost(state, Durability.relaxed),
            relevant: row.relevant,
          );
          printOnFailure('${row.name}: $counted');
          expect(counted.bodies, greaterThan(0), reason: row.name);
        }
      },
      timeout: t(30),
    );

    test('this system keeps the order inside one folder, and with a place it '
        'does not know only where a flushed change is on the disk', () async {
      final made = await makeTempDir('cellar_order_');
      addTearDown(() => made.delete(recursive: true));
      final folder = made.path;
      final os = currentFileSystemOs();
      expect(await os.keepsOrder(folder, then: folder), isTrue);
      expect(
        await os.keepsOrder(folder, then: null),
        !(Platform.isMacOS || Platform.isIOS),
      );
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
