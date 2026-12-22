// vm-only: the open sweep's rule for write temps and mark temps, over a
// VolatileFileSystem. A temp is removed only when its owner file exists and no
// lock holds it; an instance takes its owner file before it makes any temp.
library;

import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/src/backends/file_system/file_system_backend_native.dart'
    show fileSystemBackendWithSeams;
import 'package:cellar/src/backends/file_system/format/file_system_format.dart'
    show formatMarkName, formatMarkTempName;
import 'package:test/test.dart';

import '../../harness/timeouts.dart';
import '../../harness/volatile_file_system.dart';

const String _base = '/s/default';
const String _reserved = '$_base/.cellar';
const String _owners = '$_reserved/owners';
const String _deadOwner = '0123456789abcdef';

/// The disk records, for each write of a format mark temp, whether the owner
/// file of the writing instance already existed.
final class _RecordingDisk extends VolatileFileSystem {
  _RecordingDisk(this.ownerFile);

  final String ownerFile;
  final List<bool> ownerFirst = [];

  @override
  Future<void> writeFile(String path, Uint8List bytes) async {
    if (path.startsWith('$_reserved/$formatMarkName.') &&
        path.endsWith('.tmp')) {
      ownerFirst.add(await fileExists(ownerFile));
    }
    await super.writeFile(path, bytes);
  }
}

/// Runs the backend's first operation, which opens it and runs the open sweep.
Future<void> _open(StorageBackend backend) async {
  await backend.head('nothing');
}

void runOwnerTempsBattery() {
  group(
    'the open sweep removes a write temp only when its owner is provably gone',
    () {
      test('a temp with no owner file survives an open', () async {
        final disk = VolatileFileSystem();
        await disk.createFolder(_base);
        const name = 'x.cellar_write.0123456789abcdef0123456789abcdef';
        await disk.writeFile('$_base/$name', Uint8List.fromList([1]));
        final backend = fileSystemBackendWithSeams(_base, os: disk);
        addTearDown(() => backend.dispose());
        await _open(backend);
        expect(await disk.fileExists('$_base/$name'), isTrue);
      }, timeout: t(30));

      test('a temp whose owner file exists and is unlocked is removed, and so is the owner file', () async {
        final disk = VolatileFileSystem();
        await disk.createFolder(_base);
        await disk.createFolder(_reserved);
        await disk.createFolder(_owners);
        await disk.writeFile('$_owners/$_deadOwner', Uint8List(0));
        const name = 'x.cellar_write.${_deadOwner}0123456789abcdef';
        await disk.writeFile('$_base/$name', Uint8List.fromList([1]));
        final backend = fileSystemBackendWithSeams(_base, os: disk);
        addTearDown(() => backend.dispose());
        await _open(backend);
        expect(await disk.fileExists('$_base/$name'), isFalse);
        expect(await disk.fileExists('$_owners/$_deadOwner'), isFalse);
      }, timeout: t(30));

      test('a dead owner with three temps loses all three', () async {
        final disk = VolatileFileSystem();
        await disk.createFolder(_base);
        await disk.createFolder(_reserved);
        await disk.createFolder(_owners);
        await disk.writeFile('$_owners/$_deadOwner', Uint8List(0));
        final names = [
          for (final key in ['a', 'b', 'c'])
            '$key.cellar_write.${_deadOwner}0123456789abcdef',
        ];
        for (final name in names) {
          await disk.writeFile('$_base/$name', Uint8List.fromList([1]));
        }
        final backend = fileSystemBackendWithSeams(_base, os: disk);
        addTearDown(() => backend.dispose());
        await _open(backend);
        for (final name in names) {
          expect(await disk.fileExists('$_base/$name'), isFalse, reason: name);
        }
        expect(await disk.fileExists('$_owners/$_deadOwner'), isFalse);
      }, timeout: t(30));

      test('the first open takes its owner file before it writes its format mark temp', () async {
        const ownerId = 'aaaaaaaaaaaaaaaa';
        final disk = _RecordingDisk('$_owners/$ownerId');
        final backend = fileSystemBackendWithSeams(
          _base,
          os: disk,
          ownerId: ownerId,
        );
        addTearDown(() => backend.dispose());
        await backend.write('k', Uint8List.fromList([1]));
        expect(disk.ownerFirst, isNotEmpty);
        expect(disk.ownerFirst.every((owned) => owned), isTrue);
      }, timeout: t(30));

      test('a crash-free first open leaves no mark temp behind', () async {
        final disk = VolatileFileSystem();
        final backend = fileSystemBackendWithSeams(_base, os: disk);
        addTearDown(() => backend.dispose());
        await backend.write('k', Uint8List.fromList([1]));
        final left = [
          for (final entity
              in await disk.listFolder(_reserved, recursive: false).toList())
            if (formatMarkTempName.hasMatch(entity.path.split('/').last))
              entity.path,
        ];
        expect(left, isEmpty);
      }, timeout: t(30));
    },
  );
}
