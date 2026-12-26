// Laws for what a commit leaves on the disk: the files a commit makes depend
// on the disk and the call only, never on what the instance did before, and a
// sidecar is removed only when its body is known to be exact.

import 'dart:convert';
import 'dart:typed_data';

import 'package:cellar/backend.dart' hide FileSystemBackend;
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:test/test.dart';

import '../../harness/volatile_file_system.dart';
import '../../harness/whole_second_disk.dart';

final DateTime _fixed = DateTime.utc(2030, 1, 1, 0, 0, 0, 123, 456);

Uint8List _text(String s) => Uint8List.fromList(s.codeUnits);

/// Removes the time-like fields from a decoded sidecar, so two sidecars that
/// differ only in stamps compare equal.
Object? _withoutTimes(Object? value) {
  if (value is Map) {
    return {
      for (final e in value.entries)
        if (e.key != 'stamp' && e.key != 'fill' && e.key != 'modified')
          e.key: _withoutTimes(e.value),
    };
  }
  return value;
}

/// The files under [folder] other than the reserved folder and the warm-up
/// object, with their bytes; a sidecar is compared without its stamps.
Future<Map<String, String>> _folderOf(
  VolatileFileSystem disk,
  String folder,
) async {
  final out = <String, String>{};
  await for (final entry in disk.listFolder(folder, recursive: true)) {
    if (!entry.isFile || entry.path.contains('/.cellar')) continue;
    if (entry.path.contains('/warm')) continue;
    final bytes = await disk.readFile(entry.path);
    out[entry.path] = entry.path.endsWith('.meta.json')
        ? jsonEncode(_withoutTimes(jsonDecode(utf8.decode(bytes))))
        : String.fromCharCodes(bytes);
  }
  return out;
}

/// Starting files, written by an instance that is not the one under test.
Future<void> _start(VolatileFileSystem disk, String kind) async {
  final writer = fileSystemBackendWithSeams('/s', os: disk);
  switch (kind) {
    case 'metadata':
      await writer.write('k', _text('aaaaaaaa'));
    case 'clear':
    case 'move':
      await writer.write(
        'k',
        _text('aaaaaaaa'),
        WriteOptions(metadata: {'a': 'b'}),
      );
  }
}

/// One commit of [kind] by [instance], after a warm-up fill when [warm].
Future<void> _commit(
  FileSystemBackend instance,
  String kind, {
  required bool warm,
}) async {
  if (warm) await instance.write('warm', _text('warmwarm'));
  switch (kind) {
    case 'fill':
      await instance.write('k', _text('aaaaaaaa'));
    case 'metadata':
      await instance.replaceMetadata('k', metadata: {'a': 'b'});
    case 'clear':
      await instance.replaceMetadata('k', metadata: const {});
    case 'move':
      await instance.capabilities.mover!.move('k', 'j');
  }
}

/// The files of one commit of [kind] on a fresh disk, made by a fresh
/// instance (`warm` false) or by one that has already filled another body.
Future<Map<String, String>> _outcome({
  required bool rounding,
  required String kind,
  required bool warm,
}) async {
  final disk = rounding
      ? wholeSecondDisk(_fixed)
      : VolatileFileSystem(now: () => _fixed);
  await disk.createFolder('/s');
  await _start(disk, kind);
  await _commit(fileSystemBackendWithSeams('/s', os: disk), kind, warm: warm);
  return _folderOf(disk, '/s');
}

final _revOf = RegExp(r'"rev":"r[0-9a-f]{32}"');

/// The files with each sidecar's random rev replaced by a fixed text.
Map<String, String> _withoutRevs(Map<String, String> files) => {
  for (final e in files.entries)
    e.key: e.value.replaceAll(_revOf, '"rev":"<rev>"'),
};

void registerFileSystemInstanceTests() {
  group('a commit leaves the same files whatever the instance did before', () {
    for (final rounding in [false, true]) {
      for (final kind in ['fill', 'metadata', 'clear', 'move']) {
        test('instance law: $kind on the ${rounding ? 'rounding' : 'plain'} '
            'disk: a fresh instance and a warm one leave the same files', () async {
          final fresh = await _outcome(
            rounding: rounding,
            kind: kind,
            warm: false,
          );
          final warm = await _outcome(
            rounding: rounding,
            kind: kind,
            warm: true,
          );
          // Every commit draws its rev at random, so two runs never share one:
          // the comparison is of everything else, and each sidecar on both
          // sides must hold a rev.
          for (final files in [fresh, warm]) {
            for (final entry in files.entries) {
              if (!entry.key.endsWith('.meta.json')) continue;
              expect(_revOf.hasMatch(entry.value), isTrue, reason: entry.key);
            }
          }
          expect(_withoutRevs(warm), _withoutRevs(fresh));
        });
      }
    }
  });

  group('a clear never removes a sidecar', () {
    test(
      'a clear on a rounding disk keeps a sidecar, and the etag is a new rev',
      () async {
        final disk = wholeSecondDisk(_fixed);
        await disk.createFolder('/s');
        await _start(disk, 'clear');
        final before = (await fileSystemBackendWithSeams(
          '/s',
          os: disk,
        ).head('k'))!.etag;
        await fileSystemBackendWithSeams(
          '/s',
          os: disk,
        ).replaceMetadata('k', metadata: const {});
        expect(await disk.fileExists('/s/k.meta.json'), isTrue);
        final after = (await fileSystemBackendWithSeams(
          '/s',
          os: disk,
        ).head('k'))!.etag;
        expect(after, startsWith('r'));
        expect(after, isNot(before));
      },
    );

    test('a sidecar with no fill, written before this change, is never removed '
        'by a clear', () async {
      final disk = VolatileFileSystem(now: () => _fixed);
      await disk.createFolder('/s');
      await disk.writeFile('/s/k', _text('aaaaaaaa'));
      await disk.setModified('/s/k', _fixed);
      final legacy = {
        'contentType': null,
        'metadata': {'a': 'b'},
        'body': {'size': 8, 'modified': _fixed.microsecondsSinceEpoch},
      };
      await disk.writeFile('/s/k.meta.json', _text(jsonEncode(legacy)));
      await fileSystemBackendWithSeams(
        '/s',
        os: disk,
      ).replaceMetadata('k', metadata: const {});
      expect(await disk.fileExists('/s/k.meta.json'), isTrue);
    });

    test(
      'on a rounding disk no fill leaves a body without a sidecar',
      () async {
        final disk = wholeSecondDisk(_fixed);
        await disk.createFolder('/s');
        await fileSystemBackendWithSeams(
          '/s',
          os: disk,
        ).write('k', _text('aaaaaaaa'));
        expect(await disk.fileExists('/s/k.meta.json'), isTrue);
      },
    );
  });
}
