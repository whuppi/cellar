// vm-only: opens file system backends over a VolatileFileSystem.
/// What a power cut may take from each act of the file system store, and from
/// each "copy, then retire the source", at `relaxed` on a disk with Apple's
/// barrier flush. It prints; it asserts nothing.
library;

import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart';
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart'
    show fileSystemBackendWithSeams;
import 'package:cellar/src/decorators/chunked_upgrade/chunked_backend_upgrade.dart'
    show chunkedBackendUpgradeDrained;
import 'package:test/test.dart';

import '../../harness/retire_probe.dart';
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

Cellar _cellar(VolatileFileSystem disk) => Cellar.withBackends({
  'a': _open(disk, '/a'),
  'b': _open(disk, '/b'),
}, defaultBucket: 'a');

Future<void> _writeOld(StorageBackend old, String key) async {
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

void runRetireOrderProbe() {
  void probe(
    String label, {
    required Future<void> Function(VolatileFileSystem disk) arrange,
    required Future<void> Function(VolatileFileSystem disk) act,
    required Future<Loss?> Function(VolatileFileSystem disk) lost,
  }) => test(label, () async {
    print(
      await probeRetire(
        label: label,
        arrange: () async {
          final disk = VolatileFileSystem(flushModel: FlushModel.barrier);
          await _open(disk, '/a').write('other', Uint8List(1));
          await arrange(disk);
          return disk;
        },
        act: act,
        lost: lost,
      ),
    );
  }, timeout: const Timeout(Duration(minutes: 30)));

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
        probe(
          '$name ${over ? 'over an object' : 'to a new key'}, '
          '${metadata ? 'metadata' : 'no metadata'}',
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

  probe(
    'replaceMetadata',
    arrange: (disk) => _put(_open(disk, '/a'), 'k', _old),
    act: (disk) => _open(disk, '/a').replaceMetadata('k', metadata: {'n': '1'}),
    lost: (disk) =>
        _check([(_open(disk, '/a'), 'k')], [_old, (body: _old.body, n: '1')]),
  );

  probe(
    'delete',
    arrange: (disk) => _put(_open(disk, '/a'), 'k', _old),
    act: (disk) => _open(disk, '/a').delete('k'),
    lost: (disk) => _check([(_open(disk, '/a'), 'k')], [_old], mayBeGone: true),
  );

  for (final (from, to) in [('k', 'l'), ('x/k', 'y/l')]) {
    probe(
      'mover.move $from to $to',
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

  probe(
    'Cellar.move across buckets',
    arrange: (disk) async {
      await _put(_open(disk, '/a'), 'k', _new);
      await _open(disk, '/b').write('other', Uint8List(1));
    },
    act: (disk) async {
      final cellar = _cellar(disk);
      await cellar.open();
      await cellar.move('k', 'k', bucket: 'a', toBucket: 'b');
    },
    lost: (disk) =>
        _check([(_open(disk, '/b'), 'k'), (_open(disk, '/a'), 'k')], [_new]),
  );

  for (final (label, old, current) in [
    ('one folder', '/a', '/a'),
    ('two folders', '/a', '/b'),
  ]) {
    ChunkedBackendUpgrade open(VolatileFileSystem disk) {
      final oldStore = _open(disk, old);
      return ChunkedBackendUpgrade(
        oldStore: oldStore,
        current: old == current ? oldStore : _open(disk, current),
      );
    }

    probe(
      'chunk upgrade in $label',
      arrange: (disk) async {
        await _writeOld(_open(disk, old), 'k');
        await _open(disk, current).write('other', Uint8List(1));
      },
      act: (disk) => chunkedBackendUpgradeDrained(open(disk)),
      lost: (disk) async {
        final upgrade = open(disk);
        try {
          await chunkedBackendUpgradeDrained(upgrade);
        } on StorageError {
          // The read below says what is left.
        }
        return _check([(upgrade, 'k')], [_new]);
      },
    );
  }
}
