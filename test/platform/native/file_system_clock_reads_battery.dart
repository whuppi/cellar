import 'dart:convert';
import 'dart:io' show OSError, PathNotFoundException;
import 'dart:typed_data';

import 'package:cellar/backend.dart' hide FileSystemBackend;
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:cellar/src/format/binary_layout.dart';
import 'package:cellar/src/format/specs/file_system/format_2_0.dart'
    show fileSystemClockLayout2_0;
import 'package:test/test.dart';

import '../../harness/volatile_file_system.dart';

const _clock = '/s/.cellar/clock';
const _mark = '/s/.cellar/format';

/// A fake disk that records every `fileExists` of the clock file, and names a
/// missing clock the way `dart:io` does: a [PathNotFoundException]. The shared
/// fake names it with the base type, which takes the fallback in the epoch read.
final class _ClockProbe extends VolatileFileSystem {
  final List<String> clockExists = [];

  /// Every read of the clock file: a `readFile` or a `fileExists` of it.
  int clockReads = 0;

  @override
  Future<bool> fileExists(String path) {
    if (path == _clock) {
      clockExists.add(path);
      clockReads++;
    }
    return super.fileExists(path);
  }

  @override
  Future<Uint8List> readFile(String path) async {
    if (path == _clock) clockReads++;
    if (path == _clock && !await super.fileExists(path)) {
      throw PathNotFoundException(
        path,
        const OSError('No such file or directory', 2),
      );
    }
    return super.readFile(path);
  }
}

Uint8List _bytes(String s) => Uint8List.fromList(utf8.encode(s));

/// What a newer build leaves on the disk: its mark raised by [extra], and,
/// when [bumpEpoch], the clock's epoch moved on, as its raise does under all
/// stripes.
Future<void> _raise(
  VolatileFileSystem disk,
  Map<String, Object?> extra, {
  required bool bumpEpoch,
}) async {
  final mark = (jsonDecode(utf8.decode(await disk.readFile(_mark))) as Map)
      .cast<String, Object?>();
  await disk.overwriteFile(_mark, _bytes(jsonEncode({...mark, ...extra})));
  if (bumpEpoch) {
    final clock = decodeLayout(
      fileSystemClockLayout2_0,
      await disk.readFile(_clock),
    );
    await disk.overwriteFile(
      _clock,
      encodeLayout(fileSystemClockLayout2_0, {
        'epoch': clock['epoch']! + 1,
        'commits': clock['commits']!,
      }),
    );
  }
}

Future<(_ClockProbe, FileSystemBackend)> _open() async {
  final disk = _ClockProbe();
  await disk.createFolder('/s');
  final backend = fileSystemBackendWithSeams('/s', os: disk);
  return (disk, backend);
}

void registerFileSystemClockReadTests() {
  group('the clock is read once for each permission and once for each tick', () {
    test(
      'a commit over a folder with no clock file asks the clock with one read, '
      'never fileExists',
      () async {
        final (disk, backend) = await _open();
        addTearDown(backend.dispose);

        await backend.write('k', _bytes('one'));

        expect(disk.clockExists, isEmpty);
      },
    );

    test(
      'a newer reader mark that moves the epoch refuses a write under ifMatch '
      'as incompatible, not as a precondition failure',
      () async {
        final (disk, backend) = await _open();
        addTearDown(backend.dispose);
        await backend.write('k', _bytes('one'));
        final etag = (await backend.head('k'))!.etag!;

        await _raise(disk, {'reader': 1}, bumpEpoch: true);

        await expectLater(
          backend.write('k', _bytes('two'), WriteOptions(ifMatch: etag)),
          throwsA(isA<IncompatibleStoreError>()),
        );
      },
    );

    test(
      'a newer reader mark that moves the epoch refuses a delete of a missing '
      'key as incompatible, and the delete does not return',
      () async {
        final (disk, backend) = await _open();
        addTearDown(backend.dispose);
        await backend.write('k', _bytes('one'));

        await _raise(disk, {'reader': 1}, bumpEpoch: true);

        await expectLater(
          backend.delete('missing'),
          throwsA(isA<IncompatibleStoreError>()),
        );
      },
    );

    test('a newer writer mark that moves the epoch refuses an age stamp as '
        'readable, and the sidecar is unchanged', () async {
      final (disk, backend) = await _open();
      addTearDown(backend.dispose);
      await backend.write(
        's',
        _bytes('one'),
        const WriteOptions(metadata: {'m': '1'}),
      );
      final etag = (await backend.head('s'))!.etag!;
      final sidecar = await disk.readFile('/s/s.meta.json');

      await _raise(disk, {'writer': 1}, bumpEpoch: true);

      await expectLater(
        backend.capabilities.ageStamps!.stamp(
          's',
          agedFrom: DateTime.utc(2026),
          ifMatch: etag,
        ),
        throwsA(
          isA<IncompatibleStoreError>().having(
            (e) => e.readable,
            'readable',
            isTrue,
          ),
        ),
      );
      expect(await disk.readFile('/s/s.meta.json'), sidecar);
    });

    test(
      'a write, a stream and a copy read the clock three times: one fill, one '
      'commit, one tick',
      () async {
        final (disk, backend) = await _open();
        addTearDown(backend.dispose);
        await backend.write('warm', _bytes('one'));
        await backend.write('src', _bytes('two'));

        Future<int> readsOf(Future<void> Function() op) async {
          disk.clockReads = 0;
          await op();
          return disk.clockReads;
        }

        expect(
          await readsOf(() => backend.write('w', _bytes('three'))),
          3,
          reason: 'a write',
        );
        expect(
          await readsOf(
            () => backend.writeStream('s', Stream.value(_bytes('four'))),
          ),
          3,
          reason: 'a stream',
        );
        expect(
          await readsOf(() => backend.copy('src', 'c')),
          3,
          reason: 'a copy',
        );
      },
    );
  });

  group('a missing key, an exists and a listing answer only under a mark this build may use', () {
    Future<(_ClockProbe, FileSystemBackend)> stale() async {
      final (disk, backend) = await _open();
      addTearDown(backend.dispose);
      await backend.write('k', _bytes('one'));
      await backend.write('keep', _bytes('two'));
      await disk.deleteFile('/s/k');
      await _raise(disk, {'reader': 1}, bumpEpoch: true);
      return (disk, backend);
    }

    test('a read of the missing key is refused as incompatible', () async {
      final (_, backend) = await stale();
      await expectLater(
        backend.read('k'),
        throwsA(isA<IncompatibleStoreError>()),
      );
    });

    test('a stream of the missing key is refused as incompatible', () async {
      final (_, backend) = await stale();
      await expectLater(
        backend.readStream('k').toList(),
        throwsA(isA<IncompatibleStoreError>()),
      );
    });

    test('a range of the missing key is refused as incompatible', () async {
      final (_, backend) = await stale();
      await expectLater(
        backend.readRange('k', start: 0, length: 1),
        throwsA(isA<IncompatibleStoreError>()),
      );
    });

    test('a verify of the missing key is refused as incompatible', () async {
      final (_, backend) = await stale();
      await expectLater(
        backend.capabilities.verifier!.verify('k'),
        throwsA(isA<IncompatibleStoreError>()),
      );
    });

    test(
      'a materialize of the missing key is refused as incompatible',
      () async {
        final (_, backend) = await stale();
        await expectLater(
          backend.capabilities.materializer!.materialize('k'),
          throwsA(isA<IncompatibleStoreError>()),
        );
      },
    );

    test('exists of the missing key is refused, not answered false', () async {
      final (_, backend) = await stale();
      await expectLater(
        backend.exists('k'),
        throwsA(isA<IncompatibleStoreError>()),
      );
    });

    test('a listing page is refused at its end, not answered short', () async {
      final (_, backend) = await stale();
      await expectLater(
        backend.listPage('', limit: 10),
        throwsA(isA<IncompatibleStoreError>()),
      );
    });

    test('a walk is refused at its end, not closed short', () async {
      final (_, backend) = await stale();
      await expectLater(
        backend.walk('').toList(),
        throwsA(isA<IncompatibleStoreError>()),
      );
    });
  });
}
