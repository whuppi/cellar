/// A stream materialized under a key the Windows device names take is named as
/// the linked handle names its file: never by the raw key, which opens a device.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:test/test.dart';

import '../../harness/volatile_file_system.dart';

void registerFileSystemMaterializeNameTests() {
  test('materializeStream names its file as the linked handle does, for the '
      'device name nul', () async {
    final disk = VolatileFileSystem(windowsStyle: true);
    final backend = fileSystemBackendWithSeams(r'C:\store', os: disk);
    addTearDown(backend.dispose);
    await backend.write('nul', Uint8List.fromList(utf8.encode('x')));
    final linked = await backend.materialize('nul');
    final streamed = await backend.materializeStream(
      Stream.value(Uint8List.fromList(utf8.encode('streamed'))),
      key: 'nul',
    );
    final linkedName = linked.path.split(r'\').last;
    final streamedName = streamed.path.split(r'\').last;
    expect(streamedName, linkedName);
    expect(streamedName.toLowerCase(), isNot('nul'));
  });
}
