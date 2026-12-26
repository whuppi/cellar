/// A store whose mark says a newer major than this build holds is refused with
/// `IncompatibleStoreError` by every operation, before anything changes: the
/// refusal makes no changing call on the port, and every file under the bucket
/// is as it was.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:cellar/src/contract/capabilities/cellar_names_stamper.dart';
import 'package:cellar/src/contract/capabilities/object_mover.dart';
import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/format/specs.dart' show formatSpecs;
import 'package:test/test.dart';

import '../../harness/volatile_file_system.dart';

const _root = '/store';

/// The newest major this build holds for the file system, plus one: read from
/// the spec table, never a literal.
int _newerMajor() {
  final majors = formatSpecs['file_system']!.map((spec) => spec.major);
  return majors.reduce((a, b) => a > b ? a : b) + 1;
}

/// A disk holding a few objects and a volume, its mark rewritten to a newer
/// major. The mark is the one the backend wrote, with only `v` changed.
Future<VolatileFileSystem> _newerStore() async {
  final disk = VolatileFileSystem();
  final writer = fileSystemBackendWithSeams(_root, os: disk);
  await writer.write('a', Uint8List.fromList([1, 2, 3]));
  await writer.write('b', Uint8List.fromList([4]));
  await writer.capabilities.volumes!.create('v');
  await writer.dispose();
  final markPath = '$_root/.cellar/format';
  final mark = jsonDecode(
    utf8.decode(await disk.readFile(markPath)),
  ) as Map<String, Object?>;
  mark['v'] = _newerMajor();
  await disk.writeFile(
    markPath,
    Uint8List.fromList(utf8.encode(jsonEncode(mark))),
  );
  return disk;
}

/// Every file under the bucket with its bytes, and every folder, by path.
Future<Map<String, String>> _snapshot(VolatileFileSystem disk) async {
  final entries = <String, String>{};
  await for (final entry in disk.listFolder(_root, recursive: true)) {
    entries[entry.path] = entry.isFile
        ? base64Encode(await disk.readFile(entry.path))
        : '<folder>';
  }
  return entries;
}

Future<void> _createVolume(FileSystemBackend backend) async {
  await backend.capabilities.volumes!.create('w');
}

/// Each operation the public API offers a store, by name.
final Map<String, Future<void> Function(FileSystemBackend)> _operations = {
  'write': (b) => b.write('n', Uint8List(2)),
  'writeStream': (b) => b.writeStream('s', Stream.value([1])),
  'delete': (b) => b.delete('a'),
  'copy': (b) => b.copy('a', 'c'),
  'move': (b) => b.capabilities.mover!.move('b', 'd'),
  'replaceMetadata': (b) => b.replaceMetadata('a', metadata: {'k': 'v'}),
  'stamp': (b) => b.capabilities.ageStamps!.stamp(
    'a',
    agedFrom: DateTime.utc(2026),
    ifMatch: '',
  ),
  'moveRewritingMetadata': (b) =>
      (b.capabilities.mover! as MetadataRewritingMover).moveRewritingMetadata(
        'b',
        'd',
        (metadata) => metadata,
      ),
  'stampCellarNames': (b) => (b.capabilities.ageStamps! as CellarNamesStamper)
      .stampCellarNames('a', (metadata) => metadata),
  'clear': (b) => b.capabilities.clearer!.clear(),
  'volume create': _createVolume,
};

void registerFileSystemRefusalTests() {
  group('a newer major is refused with zero writes (file system)', () {
    for (final entry in _operations.entries) {
      test(
        '${entry.key} throws IncompatibleStoreError, makes no changing call, '
        'and leaves every file as it was',
        () async {
          final disk = await _newerStore();
          final before = await _snapshot(disk);
          final mutationsBefore = disk.mutations;
          final backend = fileSystemBackendWithSeams(_root, os: disk);
          await expectLater(
            entry.value(backend),
            throwsA(isA<IncompatibleStoreError>()),
          );
          await backend.dispose();
          expect(
            disk.mutations - mutationsBefore,
            0,
            reason: '${entry.key} made a changing call before the refusal',
          );
          expect(await _snapshot(disk), before);
        },
      );
    }
  });
}
