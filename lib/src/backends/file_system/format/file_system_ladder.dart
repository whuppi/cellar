/// The filesystem store's schema rungs. Version 1 wrote no mark. Rung 2 has two
/// parts, in this order: the names an earlier build wrote plain are renamed to
/// the names the format gives them, then a backup exclusion already on the
/// folder without a mark of cellar's is taken over, once per store, before the
/// backup setting applies. The mark is written last, and only when the names
/// were renamed and the takeover succeeded.
///
/// The format number, the mark codec and the refusal live in
/// `file_system_format.dart`.
///
/// Retirement: never (a store any released version wrote opens in every later
/// version).
library;

import 'dart:io' show FileSystemException;

import 'package:cellar/src/backends/file_system/format/file_system_format.dart';
import 'package:cellar/src/backends/file_system/format/sidecar.dart';
import 'package:cellar/src/backends/file_system/os/spec_checked_os.dart';
import 'package:cellar/src/backends/file_system/store/commit_gate.dart' show MayChange;
import 'package:cellar/src/format/record_check.dart' show Carried;
import 'package:meta/meta.dart';

export 'file_system_format.dart';

/// Whether [bytes], read from a metadata file with no object beside it, are a
/// sidecar as cellar writes one: a marked sidecar or one of the older shapes.
/// The shapes live in the sidecar codec.
bool isCellarOwnedSidecar(List<int> bytes) => Sidecar.isWrittenByCellar(bytes);

/// The version each schema rung brings the store to, in order.
const List<int> fileSystemSchemaRungVersions = [1, 2];

/// The names of the schema rungs that ran in this process, in order.
@visibleForTesting
final List<String> fileSystemSchemaRungLog = [];

/// What the schema rungs of one opening found and did.
typedef FileSystemSchemaRungs = ({
  bool marked,
  int born,
  int minor,
  Carried carried,
  FileSystemException? takeoverError,
});

/// Runs the schema rungs a store below the current version has not run yet.
/// Answers whether the store carries the current mark, the format the store was
/// born at and the minor its mark records.
///
/// [namesRung] renames the plain names, flushing what it changed, and answers
/// whether it renamed any and no name is left plain. [markRung] writes the mark
/// under the locks after a re-read, and answers whether the mark is there. The
/// mark is written only when the names are clean and the takeover succeeded: a
/// takeover that failed leaves the names renamed, with no mark, for the next
/// open to finish.
/// Errors of the names part fail the opening. A read-only open runs the
/// takeover's side effects but writes no mark.
Future<FileSystemSchemaRungs> runFileSystemSchemaRungs({
  required SpecCheckedFileSystemOs os,
  required MayChange change,
  required String folder,
  required String reservedFolder,
  required Future<bool> Function() namesRung,
  required Future<bool> Function() markRung,
}) async {
  final mark = await readFileSystemFormatMark(os, reservedFolder);
  refuseNewerFileSystemFormatMark(mark, reservedFolder);
  final version = mark.version;
  if (version >= fileSystemFormatVersion) {
    return (
      marked: true,
      born: mark.born,
      minor: mark.minor,
      carried: mark.carried,
      takeoverError: null,
    );
  }
  var clean = false;
  var marked = false;
  FileSystemException? takeoverError;
  for (final to in fileSystemSchemaRungVersions) {
    if (to <= version) continue;
    if (to == 2) {
      clean = await namesRung();
      try {
        await change.os.takeOverBackupExclusion(folder);
      } on FileSystemException catch (error) {
        takeoverError = error;
      }
      fileSystemSchemaRungLog.add('to:2');
    }
  }
  if (clean && takeoverError == null) {
    marked = await markRung();
  }
  return (
    marked: marked,
    born: mark.born,
    minor: mark.minor,
    carried: mark.carried,
    takeoverError: takeoverError,
  );
}
