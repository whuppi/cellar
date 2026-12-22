// vm-only: packs a store folder into one gzipped pack, and unpacks it with its
// times. The pack format itself is in tool/compat/core/pack.dart.
library;

import 'dart:io';
import 'dart:typed_data';

import '../core/pack.dart';

/// The pack of the store folder [folder], gzipped. Every folder and file under
/// it is an entry, with its modification time as the disk holds it; a link is an
/// error, since a store holds none.
Future<Uint8List> packFolder(String folder) async {
  final base = folder.endsWith('/')
      ? folder.substring(0, folder.length - 1)
      : folder;
  final entries = <PackEntry>[];
  await for (final entity in Directory(
    base,
  ).list(recursive: true, followLinks: false)) {
    final relative = entity.path
        .substring(base.length + 1)
        .replaceAll(r'\', '/');
    if (entity is Link) {
      throw StateError('$relative is a link; a store holds none');
    }
    final micros = (await entity.stat()).modified.microsecondsSinceEpoch;
    if (entity is File) {
      entries.add(PackEntry.file(relative, micros, await entity.readAsBytes()));
    } else {
      entries.add(PackEntry.folder(relative, micros));
    }
  }
  return Uint8List.fromList(gzip.encode(encodePack(entries)));
}

/// Unpacks [gz], a gzipped pack, into [folder], which must not hold the store
/// yet. Each file gets its recorded modification time. A folder's recorded time
/// is not restored: no decision in lib/ reads a folder's time (the only read is
/// `statFolder` in `file_system_os.dart`, and nothing calls it; check with
/// `grep -rn statFolder lib`), so restoring it would need a platform-specific
/// tool for no effect. The pack still holds it.
Future<void> unpackInto(Uint8List gz, String folder) async {
  final base = folder.endsWith('/')
      ? folder.substring(0, folder.length - 1)
      : folder;
  final entries = decodePack(Uint8List.fromList(gzip.decode(gz)));
  for (final entry in entries) {
    final path = '$base/${entry.path}';
    if (entry.isFolder) {
      Directory(path).createSync(recursive: true);
    } else {
      File(path).parent.createSync(recursive: true);
      File(path).writeAsBytesSync(entry.bytes!);
    }
  }
  for (final entry in entries) {
    if (entry.isFolder) continue;
    File('$base/${entry.path}').setLastModifiedSync(_utc(entry.modifiedMicros));
  }
}

DateTime _utc(int micros) =>
    DateTime.fromMicrosecondsSinceEpoch(micros, isUtc: true);
