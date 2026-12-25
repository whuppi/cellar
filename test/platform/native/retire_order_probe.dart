// vm-only: opens file system backends over a VolatileFileSystem.
/// What a power cut may take from each "copy, then retire the source", at
/// `relaxed` on a disk with Apple's barrier flush. It prints; it asserts
/// nothing.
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

final Uint8List _body = Uint8List.fromList([
  for (var i = 0; i < 9000; i++) i & 0xff,
]);

VolatileFileSystem _disk() =>
    VolatileFileSystem(flushModel: FlushModel.barrier);

StorageBackend _open(VolatileFileSystem disk, String folder) =>
    fileSystemBackendWithSeams(folder, os: disk);

Future<void> _writeOld(StorageBackend old, String key) async {
  await old.write('${key}__g0__c0', _body);
  await old.write(
    '${key}__manifest',
    Uint8List(0),
    WriteOptions(
      metadata: {
        'n': '1',
        'generation': '0',
        'chunkCount': '1',
        'totalSize': '${_body.length}',
      },
    ),
  );
}

/// Null when one of [places] holds the whole object: its body and its
/// caller's metadata.
Future<String?> _none(List<(StorageBackend, String)> places) async {
  final said = <String>[];
  for (final (store, key) in places) {
    try {
      if ('${await store.read(key)}' != '$_body') {
        said.add('other bytes');
      } else if ((await store.head(key))?.metadata['n'] != '1') {
        said.add('whole bytes, METADATA GONE');
      } else {
        return null;
      }
    } on StorageError catch (error) {
      said.add('${error.runtimeType}');
    }
  }
  return said.join(', ');
}

const _meta = WriteOptions(metadata: {'n': '1'});

Cellar _cellar(VolatileFileSystem disk) => Cellar.withBackends({
  'a': _open(disk, '/a'),
  'b': _open(disk, '/b'),
}, defaultBucket: 'a');

void runRetireOrderProbe() {
  void probe(
    String label, {
    required Future<void> Function(VolatileFileSystem disk) arrange,
    required Future<void> Function(VolatileFileSystem disk) act,
    required Future<String?> Function(VolatileFileSystem disk) lost,
  }) => test(label, () async {
    print(
      await probeRetire(
        label: label,
        arrange: () async {
          final disk = _disk();
          await arrange(disk);
          return disk;
        },
        act: act,
        lost: lost,
      ),
    );
  }, timeout: const Timeout(Duration(minutes: 30)));

  for (final (from, to) in [('k', 'l'), ('x/k', 'y/l')]) {
    probe(
      'mover.move $from to $to',
      arrange: (disk) async {
        final store = _open(disk, '/a');
        await store.write(from, _body, _meta);
        await store.write('y/other', Uint8List(1));
      },
      act: (disk) => _open(disk, '/a').capabilities.mover!.move(from, to),
      lost: (disk) {
        final store = _open(disk, '/a');
        return _none([(store, to), (store, from)]);
      },
    );
  }

  probe(
    'Cellar.move across buckets',
    arrange: (disk) async {
      await _open(disk, '/a').write('k', _body, _meta);
      await _open(disk, '/b').write('other', Uint8List(1));
    },
    act: (disk) async {
      final cellar = _cellar(disk);
      await cellar.open();
      await cellar.move('k', 'k', bucket: 'a', toBucket: 'b');
    },
    lost: (disk) => _none([(_open(disk, '/b'), 'k'), (_open(disk, '/a'), 'k')]),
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
        return _none([(upgrade, 'k')]);
      },
    );
  }
}
