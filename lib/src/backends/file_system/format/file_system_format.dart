/// The filesystem store's format number, mark codec and refusal.
///
/// The mark is a JSON map: `v` is the layout version, `born` is the format
/// the store was created at (absent means 1; written once and never
/// rewritten), `writer` is the newest cellar version that wrote the store,
/// and every other field is kept on a rewrite.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/core/cellar_version.dart';
import 'package:cellar/src/core/errors.dart' show IncompatibleStoreError;

/// The format version this code writes.
const int fileSystemFormatVersion = 2;

/// The format mark's name under the store's reserved folder. Frozen: stored
/// files carry it.
const String formatMarkName = 'format';

const String _versionField = 'v';
const String _bornField = 'born';
const String _writerField = 'writer';

/// One filesystem format mark as read from storage.
final class FileSystemFormatMark {
  /// Builds a read mark; [present] is false when no readable mark exists.
  const FileSystemFormatMark({
    required this.version,
    required this.born,
    required this.writer,
    required this.extra,
    required this.present,
  });

  /// The layout version the mark states; 1 when absent.
  final int version;

  /// The format the store was born at; 1 when the mark lacks it.
  final int born;

  /// The newest cellar version that wrote the store, or null.
  final String? writer;

  /// Fields of the mark this build does not know, kept on a rewrite.
  final Map<String, Object?> extra;

  /// Whether a readable mark was found.
  final bool present;
}

const FileSystemFormatMark _absent = FileSystemFormatMark(
  version: 1,
  born: 1,
  writer: null,
  extra: {},
  present: false,
);

/// Reads the format mark at [reservedFolder]. An absent or unparseable mark,
/// and one without a readable version, reads as version 1 and born 1.
Future<FileSystemFormatMark> readFileSystemFormatMark(
  FileSystemOs os,
  String reservedFolder,
) async {
  final path = '$reservedFolder/$formatMarkName';
  if (!await os.fileExists(path)) return _absent;
  try {
    final json = jsonDecode(utf8.decode(await os.readFile(path)));
    if (json is Map) {
      final map = json.cast<String, Object?>();
      final v = map[_versionField];
      if (v is int && v >= 1) {
        final writer = map[_writerField];
        final born = map[_bornField];
        return FileSystemFormatMark(
          version: v,
          born: born is int && born >= 1 ? born : 1,
          writer: writer is String ? writer : null,
          extra: {
            for (final entry in map.entries)
              if (entry.key != _versionField &&
                  entry.key != _bornField &&
                  entry.key != _writerField)
                entry.key: entry.value,
          },
          present: true,
        );
      }
    }
  } on FormatException {
    return _absent;
  }
  return _absent;
}

/// Reads the store's format version. An absent mark, or one that does not
/// parse, reads as version 1, so the ladder runs and writes the mark again.
Future<int> readFileSystemFormatVersion(
  FileSystemOs os,
  String reservedFolder,
) async => (await readFileSystemFormatMark(os, reservedFolder)).version;

/// Refuses a mark newer than this build.
void refuseNewerFileSystemFormatMark(
  FileSystemFormatMark mark,
  String reservedFolder,
) {
  if (mark.version > fileSystemFormatVersion) {
    throw IncompatibleStoreError(
      key: '$reservedFolder/$formatMarkName',
      found: mark.version,
      opensOldest: 1,
      opensNewest: fileSystemFormatVersion,
    );
  }
}

/// Writes the format mark of [version], naming this build as its newest
/// writer, at the reserved folder the store already has, with no read first:
/// the caller carries the [born] and unknown [extra] fields it keeps.
Future<void> writeFileSystemFormatMark(
  FileSystemOs os,
  String reservedFolder, {
  required int version,
  required int born,
  Map<String, Object?> extra = const {},
}) async {
  final map = <String, Object?>{
    ...extra,
    _versionField: version,
    _bornField: born,
    _writerField: cellarVersion,
  };
  await os.writeFile(
    '$reservedFolder/$formatMarkName',
    Uint8List.fromList(utf8.encode(jsonEncode(map))),
  );
}

/// Writes the format mark of [version], naming this build as its newest
/// writer, at the reserved folder the store already has. An existing mark's
/// `born` and unknown fields are kept; a new mark takes [born], or [version]
/// when [born] is absent. A crash mid-write leaves a mark that does not
/// parse, which reads as version 1; the next write writes the mark again.
Future<void> writeFileSystemFormatVersion(
  FileSystemOs os,
  String reservedFolder,
  int version, {
  int? born,
}) async {
  final existing = await readFileSystemFormatMark(os, reservedFolder);
  await writeFileSystemFormatMark(
    os,
    reservedFolder,
    version: version,
    born: existing.present ? existing.born : (born ?? version),
    extra: existing.present ? existing.extra : const {},
  );
}
