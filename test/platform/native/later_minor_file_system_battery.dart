/// The later-minor battery over the file-system owner: the injection written
/// by hand through the raw disk, into the store the compat driver wrote. The
/// shared part (test/batteries/later_minor_shared.dart) runs the seeds. Run by
/// the native suite.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:cellar/backend.dart' hide FileSystemBackend;
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:test/test.dart';

import '../../batteries/later_minor_shared.dart';
import '../../harness/timeouts.dart';
import '../../harness/volatile_file_system.dart';

const String _root = '/store';
const String _markPath = '$_root/.cellar/format';
const String _strangerFile = '$_root/.cellar/later.bin';
const String _strangerFolderFile = '$_root/.cellar/later/x.bin';
final Uint8List _strangerFolderBytes = Uint8List.fromList([1, 1]);

/// The file-system medium of one seed: a volatile disk the engine reopens over.
final class FileSystemLaterMinor implements LaterMinorOwner {
  final VolatileFileSystem _disk = VolatileFileSystem(
    now: () => DateTime.utc(2026),
  );

  @override
  String get label => 'file_system';

  @override
  StorageBackend engine(Durability? durability) =>
      fileSystemBackendWithSeams(_root, os: _disk, durability: durability!);

  /// The keys of every sidecar on the disk outside the reserved folder.
  Future<List<String>> _sidecarKeys() async {
    final keys = <String>[];
    await for (final entry in _disk.listFolder(_root, recursive: true)) {
      if (!entry.isFile) continue;
      final path = entry.path;
      if (!path.endsWith('.meta.json') || path.startsWith('$_root/.cellar/')) {
        continue;
      }
      keys.add(
        path.substring(_root.length + 1, path.length - '.meta.json'.length),
      );
    }
    keys.sort();
    return keys;
  }

  @override
  Future<List<String>> objectKeys() async => [
    for (final key in await _sidecarKeys())
      if (await _disk.fileExists('$_root/$key')) key,
  ];

  Future<Map<String, Object?>> _readJson(String path) async =>
      (jsonDecode(utf8.decode(await _disk.readFile(path))) as Map)
          .cast<String, Object?>();

  Future<void> _writeJson(String path, Map<String, Object?> json) =>
      _disk.writeFile(path, Uint8List.fromList(utf8.encode(jsonEncode(json))));

  @override
  Future<void> inject() async {
    for (final key in await objectKeys()) {
      final path = '$_root/$key.meta.json';
      final json = await _readJson(path);
      json[laterMinorField] = laterMinorFieldValue;
      (json['body']! as Map)[laterMinorField] = laterMinorFieldValue;
      await _writeJson(path, json);
    }
    final mark = await _readJson(_markPath);
    mark['minor'] = laterMinorMinor;
    mark[laterMinorMarkField] = laterMinorMarkValue;
    await _writeJson(_markPath, mark);
    await _disk.writeFile(_strangerFile, laterMinorStrangerBytes);
    await _disk.createFolder('$_root/.cellar/later');
    await _disk.writeFile(_strangerFolderFile, _strangerFolderBytes);
  }

  @override
  Future<bool> holdsField(String key) async {
    final json = await _readJson('$_root/$key.meta.json');
    final holds = json.containsKey(laterMinorField);
    expect(
      (json['body']! as Map).containsKey(laterMinorField),
      holds,
      reason:
          'the field of the body identity of $key does not go with the '
          'field of its record',
    );
    return holds;
  }

  @override
  Future<void> expectWhole(String label) async {
    // A move deletes the source's sidecar last, and a sidecar without a body is
    // no object: a sidecar left behind by a move is a difference.
    final orphans = [
      for (final key in await _sidecarKeys())
        if (!await _disk.fileExists('$_root/$key')) key,
    ];
    expect(
      orphans,
      isEmpty,
      reason:
          '$label: sidecars without a body, which a move should have deleted: $orphans',
    );
  }

  @override
  Future<void> expectReservedKept(String label) async {
    final mark = await _readJson(_markPath);
    expect(
      mark['minor'],
      laterMinorMinor,
      reason: '$label: the mark lost its higher minor',
    );
    expect(
      mark[laterMinorMarkField],
      laterMinorMarkValue,
      reason: '$label: the mark lost its field',
    );
    expect(
      await _disk.readFile(_strangerFile),
      laterMinorStrangerBytes,
      reason: '$label: a stranger file changed',
    );
    expect(
      await _disk.readFile(_strangerFolderFile),
      _strangerFolderBytes,
      reason: '$label: a stranger in a folder changed',
    );
  }

  @override
  Future<void> expectAfterClear(String label) async {
    expect(
      await _disk.fileExists(_strangerFile),
      isFalse,
      reason: '$label: a clear kept a stranger file, S4 says it goes',
    );
    expect(
      await _disk.fileExists(_strangerFolderFile),
      isFalse,
      reason: '$label: a clear kept a stranger in a folder, S4 says it goes',
    );
    final mark = await _readJson(_markPath);
    expect(
      mark['minor'],
      laterMinorMinor,
      reason: '$label: the clear lowered the minor',
    );
  }
}

/// Registers the file-system seeds: both stacks, both durabilities.
void registerLaterMinorFileSystemTests() {
  registerLaterMinorOwner(
    'file_system',
    FileSystemLaterMinor.new,
    durabilities: const [Durability.relaxed, Durability.strict],
    seeds: laterMinorSeeds,
    timeout: t(60),
  );
  _registerNestedFields();
}

/// The fields a later build adds inside a sidecar's body identity and its
/// previous entry: an identity's field goes where the identity goes.
void _registerNestedFields() {
  group('a later minor\'s field inside a sidecar', () {
    late VolatileFileSystem disk;
    late FileSystemBackend backend;

    Future<Map<String, Object?>> sidecarOf(String key) async => (jsonDecode(
      utf8.decode(await disk.readFile('/s/$key.meta.json')),
    ) as Map).cast<String, Object?>();
    Object? fieldOf(Object? record) => (record as Map?)?[laterMinorField];

    /// `k`, written twice, with the field on every level of its sidecar.
    setUp(() async {
      disk = VolatileFileSystem();
      backend = fileSystemBackendWithSeams('/s', os: disk);
      await backend.write('k', Uint8List(3));
      await backend.write('k', Uint8List(4));
      final json = await sidecarOf('k');
      final previous = json['previous']! as Map;
      for (final level in [json, json['body']! as Map, previous]) {
        level[laterMinorField] = laterMinorFieldValue;
      }
      await disk.writeFile(
        '/s/k.meta.json',
        Uint8List.fromList(utf8.encode(jsonEncode(json))),
      );
    });
    tearDown(() => backend.dispose());

    test('a metadata change keeps the identity\'s field, and drops the '
        'previous entry with its field', () async {
      await backend.replaceMetadata('k', metadata: const {'m': '1'});
      final json = await sidecarOf('k');
      expect(fieldOf(json), laterMinorFieldValue);
      expect(fieldOf(json['body']), laterMinorFieldValue);
      expect(json.containsKey('previous'), isFalse);
    }, timeout: t(20));

    test('a stamp and a move keep the identity\'s field', () async {
      await backend.capabilities.ageStamps!.stamp(
        'k',
        agedFrom: DateTime.utc(2020),
        ifMatch: (await backend.head('k'))!.etag!,
      );
      expect(fieldOf((await sidecarOf('k'))['body']), laterMinorFieldValue);
      await backend.capabilities.mover!.move('k', 'moved');
      final json = await sidecarOf('moved');
      expect(fieldOf(json), laterMinorFieldValue);
      expect(fieldOf(json['body']), laterMinorFieldValue);
    }, timeout: t(20));

    test('a write starts a new identity without the field, and the replaced '
        'one keeps it in the previous entry', () async {
      await backend.write('k', Uint8List(5));
      final json = await sidecarOf('k');
      final previous = json['previous']! as Map;
      expect(fieldOf(json), isNull);
      expect(fieldOf(json['body']), isNull);
      expect(fieldOf(previous), laterMinorFieldValue);
      expect(fieldOf(previous['body']), laterMinorFieldValue);
    }, timeout: t(20));

    test('a body changed from outside has another identity: the field goes '
        'with the old one', () async {
      await disk.writeFile('/s/k', Uint8List(9));
      await backend.replaceMetadata('k', metadata: const {'m': '1'});
      final json = await sidecarOf('k');
      expect((json['body']! as Map)['size'], 9);
      expect(fieldOf(json['body']), isNull);
    }, timeout: t(20));
  });
}
