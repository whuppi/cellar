/// The filesystem store's format number, mark codec and refusal.
///
/// The mark is a JSON map: `v` is the layout version, `minor` is the highest
/// minor a build wrote into it, `born` is the format the store was created at
/// (absent means 1; written once and never rewritten), and every other field
/// is kept on a rewrite. A mark is written to a temp beside it and renamed over
/// it, so a crash leaves the old mark in force and a temp the open sweep
/// removes.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/spec_checked_os.dart';
import 'package:cellar/src/contract/durability.dart';
import 'package:cellar/src/contract/errors.dart'
    show CorruptedMetadataError, IncompatibleStoreError;
import 'package:cellar/src/format/mark_law.dart' show buildMinorOf;
import 'package:cellar/src/format/record_check.dart';
import 'package:cellar/src/format/specs/file_system/format_2_0.dart'
    show fileSystemFormatMark2_0;

/// The format version this code writes.
const int fileSystemFormatVersion = 2;

/// The format mark's name under the store's reserved folder. Frozen: stored
/// files carry it.
const String formatMarkName = 'format';

/// The name of a mark's temp while it is written: `format.`, the owner's
/// sixteen hex digits, the nonce's sixteen and `.tmp`, the same owner and nonce
/// an object's temp carries. Group 1 is the owner.
final RegExp formatMarkTempName = RegExp(
  r'^format\.([0-9a-f]{16})[0-9a-f]{16}\.tmp$',
);

const String _versionField = 'v';
const String _bornField = 'born';
const String _minorField = 'minor';

/// One filesystem format mark as read from storage.
final class FileSystemFormatMark {
  /// Builds a read mark; [present] is false when no readable mark exists.
  const FileSystemFormatMark({
    required this.version,
    required this.born,
    required this.minor,
    required this.carried,
    required this.present,
  });

  /// The layout version the mark states; 1 when absent.
  final int version;

  /// The format the store was born at; 1 when the mark lacks it.
  final int born;

  /// The highest minor a build wrote into the mark; 0 when the mark lacks it.
  final int minor;

  /// Fields of the mark this build does not know, kept on a rewrite.
  final Carried carried;

  /// Whether a readable mark was found.
  final bool present;
}

const FileSystemFormatMark _absent = FileSystemFormatMark(
  version: 1,
  born: 1,
  minor: 0,
  carried: Carried.none,
  present: false,
);

/// Reads the format mark at [reservedFolder]. An absent mark is format 1 and
/// born 1. A present mark that is not a JSON map with a whole version of 1 or
/// more, or whose minor is present and not a whole number of 0 or more, throws
/// [CorruptedMetadataError]: no build wrote such a mark, so it is damage, never
/// format 1.
Future<FileSystemFormatMark> readFileSystemFormatMark(
  FileSystemOs os,
  String reservedFolder,
) async {
  final path = '$reservedFolder/$formatMarkName';
  if (!await os.fileExists(path)) return _absent;
  final Object? json;
  try {
    json = jsonDecode(utf8.decode(await os.readFile(path)));
  } on FormatException catch (error) {
    throw CorruptedMetadataError(path, cause: error);
  }
  if (json is! Map) {
    throw CorruptedMetadataError(path, cause: 'the mark is not a JSON map');
  }
  final map = json.cast<String, Object?>();
  final v = map[_versionField];
  if (v is! int || v < 1) {
    throw CorruptedMetadataError(
      path,
      cause: 'the mark has no whole version of 1 or more',
    );
  }
  final minor = map[_minorField];
  if (minor != null && (minor is! int || minor < 0)) {
    throw CorruptedMetadataError(
      path,
      cause: 'the mark has a minor that is not a whole number of 0 or more',
    );
  }
  final born = map[_bornField];
  return FileSystemFormatMark(
    version: v,
    born: born is int && born >= 1 ? born : 1,
    minor: minor is int ? minor : 0,
    carried: decodeRecord(fileSystemFormatMark2_0, map).carried,
    present: true,
  );
}

/// Reads the store's format version. An absent mark reads as version 1, so
/// the ladder runs and writes the mark again; a present unreadable mark throws.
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

/// Writes the format mark of [version] at the reserved folder the store already
/// has, with no read first: the caller carries the [born], the [minor] it
/// writes (never below the store's own) and the unknown fields it keeps, given
/// as [carried]. The bytes go to a temp beside the mark, named by [tempName],
/// the owner and nonce the backend names its object temps with. The temp is
/// flushed, renamed over the mark and then the reserved folder is flushed, at
/// the bucket's [durability] as an object commit is. A failed step removes the
/// temp and rethrows.
Future<void> writeFileSystemFormatMark(
  SpecCheckedFileSystemOs os,
  String reservedFolder, {
  required int version,
  required int born,
  required String tempName,
  required int minor,
  required Durability durability,
  Carried carried = Carried.none,
}) async {
  final map = buildRecord(fileSystemFormatMark2_0, {
    _versionField: version,
    _bornField: born,
    _minorField: minor,
  }, carried: carried).map;
  final path = '$reservedFolder/$formatMarkName';
  final temp = '$reservedFolder/$formatMarkName.$tempName.tmp';
  final bytes = Uint8List.fromList(utf8.encode(jsonEncode(map)));
  try {
    await os.writeFile(temp, bytes);
    await os.flush(files: [temp], folders: const [], level: durability);
    await os.renameOver(temp, path);
    await os.flush(
      files: const [],
      folders: [reservedFolder],
      level: durability,
    );
  } on Object catch (error, stack) {
    try {
      await os.deleteFile(temp);
    } on Object {
      // The open sweep removes the temp on the next open.
    }
    Error.throwWithStackTrace(error, stack);
  }
}

/// Writes the format mark of [version] at the reserved folder the store
/// already has. An existing mark's `born` and unknown fields are kept, and its
/// minor is kept when it is higher than this build's; a new mark takes [born],
/// or [version] when [born] is absent. A crash mid-write leaves the old mark in
/// force and a temp the open sweep removes.
Future<void> writeFileSystemFormatVersion(
  SpecCheckedFileSystemOs os,
  String reservedFolder,
  int version, {
  required String tempName,
  required Durability durability,
  int? born,
}) async {
  final existing = await readFileSystemFormatMark(os, reservedFolder);
  final buildMinor = buildMinorOf('file_system');
  await writeFileSystemFormatMark(
    os,
    reservedFolder,
    version: version,
    born: existing.present ? existing.born : (born ?? version),
    tempName: tempName,
    minor: existing.minor > buildMinor ? existing.minor : buildMinor,
    durability: durability,
    carried: existing.present ? existing.carried : Carried.none,
  );
}
