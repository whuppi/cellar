/// A build that a later minor's mark refuses as `writer` sweeps nothing: it
/// removes no name, changes no byte, and its sweep returns without an error.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:test/test.dart';

import '../../harness/volatile_file_system.dart';

const _root = '/s';
const _temp = '/s/x.cellar_write.0123456789abcdef';

Uint8List _bytes(String text) => Uint8List.fromList(utf8.encode(text));

/// Every file of [disk] under the bucket, with its bytes, except the lock
/// files a build may take.
Future<Map<String, String>> _snapshot(VolatileFileSystem disk) async {
  final out = <String, String>{};
  await for (final entry in disk.listFolder(_root, recursive: true)) {
    if (!entry.isFile || entry.path.contains('/.cellar/locks/')) continue;
    out[entry.path] = utf8.decode(await disk.readFile(entry.path));
  }
  return out;
}

void registerFileSystemRefusedSweepTests() {
  test('a build refused as writer sweeps nothing and changes no byte', () async {
    final disk = VolatileFileSystem(now: () => DateTime.utc(2026));
    final owner = fileSystemBackendWithSeams(_root, os: disk);
    await owner.write('a', _bytes('one'));
    await owner.dispose();

    // A later minor's mark: this build may read the store and must change none
    // of it.
    final mark = utf8.decode(await disk.readFile('$_root/.cellar/format'));
    final later = (jsonDecode(mark) as Map).cast<String, Object?>()
      ..['writer'] = 1;
    await disk.writeFile(
      '$_root/.cellar/format',
      _bytes(jsonEncode(later)),
    );
    // A leftover of a dead owner, which any sweep given a far time would remove.
    await disk.writeFile(_temp, _bytes('half'));

    final before = await _snapshot(disk);
    final backend = fileSystemBackendWithSeams(_root, os: disk);
    addTearDown(backend.dispose);
    final far = DateTime.utc(2026).add(const Duration(days: 365));

    await backend.capabilities.leftovers!.sweep(deletionNow: far);

    expect(await disk.fileExists(_temp), isTrue, reason: 'a name was removed');
    expect(await _snapshot(disk), before, reason: 'a byte changed');
  });
}
