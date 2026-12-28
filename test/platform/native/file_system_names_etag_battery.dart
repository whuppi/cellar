/// The names rung keeps an object's etag: the etag a 1.0.0 store gives an
/// object before the first open is still its etag after the rung, and a
/// conditional write with it succeeds.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:cellar/backend.dart' hide FileSystemBackend;
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:cellar/src/backends/file_system/format/sidecar.dart'
    show objectEtag;
import 'package:test/test.dart';

import '../../harness/volatile_file_system.dart';

const _root = '/store';

Uint8List _bytes(String text) => Uint8List.fromList(utf8.encode(text));

void registerFileSystemNamesEtagTests() {
  test(
    'the names rung keeps an object\'s etag, and a conditional write with the '
    'etag from before the rung succeeds',
    () async {
      final disk = VolatileFileSystem(now: () => DateTime.utc(2026));
      await disk.createFolder(_root);
      await disk.writeFile('$_root/aA', _bytes('upper'));
      await disk.writeFile(
        '$_root/aA.meta.json',
        _bytes(
          jsonEncode({
            'contentType': 'text/plain',
            'metadata': {'a': '1'},
          }),
        ),
      );

      // The etag the 1.0.0 store gives: the body's time, the sidecar's time and
      // the size, read from the disk before any open runs the rung.
      final body = (await disk.statFile('$_root/aA'))!;
      final sidecar = (await disk.statFile('$_root/aA.meta.json'))!;
      final before = objectEtag(
        bodyModified: body.modified.microsecondsSinceEpoch,
        sidecarModified: sidecar.modified.microsecondsSinceEpoch,
        size: body.size,
        rev: null,
      );

      final backend = fileSystemBackendWithSeams(_root, os: disk);
      addTearDown(backend.dispose);
      final after = await backend.head('aA');
      expect(after, isNotNull);
      expect(
        after!.etag,
        before,
        reason: 'the rung changed the etag of an object nobody changed',
      );

      await backend.write('aA', _bytes('new'), WriteOptions(ifMatch: before));
      expect(await backend.read('aA'), _bytes('new'));
    },
  );
}
