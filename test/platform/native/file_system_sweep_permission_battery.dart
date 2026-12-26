/// A sweep's permission: one epoch check at its start, and no removal after
/// dispose has begun.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:cellar/src/format/binary_layout.dart';
import 'package:cellar/src/format/specs/file_system/format_2_0.dart'
    show fileSystemClockLayout2_0;
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:cellar/src/contract/errors.dart' show IncompatibleStoreError;
import 'package:test/test.dart';

import '../../harness/volatile_file_system.dart';

const _root = '/s';
const _ownerTemp = '/s/x.cellar_write.aaaaaaaaaaaaaaaa0000000000000001';

Uint8List _bytes(String text) => Uint8List.fromList(utf8.encode(text));

final DateTime _far = DateTime.utc(2026).add(const Duration(days: 365));

/// Rewrites the mark of the bucket with [extra] fields added.
Future<void> _addToMark(
  VolatileFileSystem disk,
  Map<String, Object?> extra,
) async {
  final path = '$_root/.cellar/format';
  final mark = (jsonDecode(utf8.decode(await disk.readFile(path))) as Map)
      .cast<String, Object?>();
  await disk.writeFile(path, _bytes(jsonEncode({...mark, ...extra})));
}

/// Writes the epoch of the clock file of the bucket: its first eight bytes.
Future<void> _raiseEpoch(VolatileFileSystem disk, int epoch) async {
  final path = '$_root/.cellar/clock';
  final fields = decodeLayout(
    fileSystemClockLayout2_0,
    await disk.readFile(path),
  );
  await disk.writeFile(
    path,
    encodeLayout(fileSystemClockLayout2_0, {...fields, 'epoch': epoch}),
  );
}

/// A disk that reports each removal of a write temp to [onTenth] after the
/// tenth one.
final class _HookedDisk extends VolatileFileSystem {
  _HookedDisk() : super(now: () => DateTime.utc(2026));

  int removed = 0;
  void Function()? onTenth;

  @override
  Future<void> deleteFile(String path) async {
    await super.deleteFile(path);
    if (path.contains('.cellar_write.')) {
      removed++;
      if (removed == 10) onTenth?.call();
    }
  }
}

void registerFileSystemSweepPermissionTests() {
  group('a sweep\'s permission', () {
    test(
      'a build that has read its mark sees a raise of writer and epoch at its '
      'next sweep: the sweep removes nothing and throws nothing',
      () async {
        final disk = VolatileFileSystem(now: () => DateTime.utc(2026));
        final owner = fileSystemBackendWithSeams(_root, os: disk);
        await owner.write('a', _bytes('one'));
        await owner.dispose();

        final running = fileSystemBackendWithSeams(_root, os: disk);
        addTearDown(running.dispose);
        await running.read('a');

        await _addToMark(disk, {'writer': 1});
        await _raiseEpoch(disk, 1);
        await disk.writeFile(_ownerTemp, _bytes('half'));

        await running.capabilities.leftovers!.sweep(deletionNow: _far);
        expect(
          await disk.fileExists(_ownerTemp),
          isTrue,
          reason: 'a sweep removed a name under a raised writer',
        );
      },
    );

    test('the same with reader: the sweep throws IncompatibleStoreError, not '
        'readable, and removes nothing', () async {
      final disk = VolatileFileSystem(now: () => DateTime.utc(2026));
      final owner = fileSystemBackendWithSeams(_root, os: disk);
      await owner.write('a', _bytes('one'));
      await owner.dispose();

      final running = fileSystemBackendWithSeams(_root, os: disk);
      addTearDown(running.dispose);
      await running.read('a');

      await _addToMark(disk, {'reader': 1});
      await _raiseEpoch(disk, 1);
      await disk.writeFile(_ownerTemp, _bytes('half'));

      await expectLater(
        running.capabilities.leftovers!.sweep(deletionNow: _far),
        throwsA(
          isA<IncompatibleStoreError>().having(
            (error) => error.readable,
            'readable',
            isFalse,
          ),
        ),
      );
      expect(await disk.fileExists(_ownerTemp), isTrue);
    });

    test(
      'a sweep that dispose interrupts stops after at most one more removal, '
      'and a later sweep throws the disposed error',
      () async {
        final disk = _HookedDisk();
        final owner = fileSystemBackendWithSeams(_root, os: disk);
        await owner.write('a', _bytes('one'));
        await owner.dispose();
        for (var i = 0; i < 200; i++) {
          final name =
              '$_root/x.cellar_write.aaaaaaaaaaaaaaaa'
              '${i.toRadixString(16).padLeft(16, '0')}';
          await disk.writeFile(name, _bytes('half'));
        }

        final backend = fileSystemBackendWithSeams(_root, os: disk);
        await backend.exists('a');
        Future<void>? closing;
        disk.onTenth = () => closing = backend.dispose();
        final before = disk.removed;

        await backend.capabilities.leftovers!.sweep(deletionNow: _far);
        await closing;

        expect(
          disk.removed - before,
          lessThanOrEqualTo(11),
          reason: 'the sweep went on removing after dispose had begun',
        );
        await expectLater(
          backend.capabilities.leftovers!.sweep(deletionNow: _far),
          throwsStateError,
        );
      },
    );
  });
}
