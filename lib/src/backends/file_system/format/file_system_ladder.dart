/// The filesystem store's schema rungs. Version 1 wrote no mark. Rung 2 renames
/// the names an earlier build wrote plain to the names the format gives them.
/// The mark is written last, and only when the names are clean.
///
/// The format number, the mark codec and the refusal live in
/// `file_system_format.dart`.
///
/// Retirement: never (a store any released version wrote opens in every later
/// version).
library;

import 'package:cellar/src/backends/file_system/format/file_system_format.dart';
import 'package:cellar/src/backends/file_system/format/sidecar.dart';
import 'package:cellar/src/backends/file_system/os/spec_checked_os.dart';
import 'package:cellar/src/format/record_check.dart' show Carried;
import 'package:meta/meta.dart';

export 'file_system_format.dart';

/// Whether [bytes], read from a metadata file with no object beside it, are a
/// sidecar as cellar writes one: a marked sidecar or one of the older shapes.
/// The shapes live in the sidecar codec.
bool isCellarOwnedSidecar(List<int> bytes) => Sidecar.isWrittenByCellar(bytes);

/// Whether [bytes], which [isCellarOwnedSidecar] accepts, are a sidecar of an
/// earlier build: it carries no mark.
bool isOlderSidecar(List<int> bytes) => Sidecar.isUnmarked(bytes);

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
});

/// Runs the schema rungs a store below the current version has not run yet.
/// Answers whether the store carries the current mark, the format the store was
/// born at and the minor its mark records.
///
/// [namesRung] renames the plain names, flushing what it changed, and answers
/// whether it renamed any and no name is left plain. [markRung] writes the mark
/// under the locks after a re-read, and answers whether the mark is there. The
/// mark is written only when the names are clean.
/// Errors of the names part fail the opening. A read-only open writes no mark.
Future<FileSystemSchemaRungs> runFileSystemSchemaRungs({
  required SpecCheckedFileSystemOs os,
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
    );
  }
  var clean = false;
  var marked = false;
  for (final to in fileSystemSchemaRungVersions) {
    if (to <= version) continue;
    if (to == 2) {
      clean = await namesRung();
      fileSystemSchemaRungLog.add('to:2');
    }
  }
  if (clean) {
    marked = await markRung();
  }
  return (
    marked: marked,
    born: mark.born,
    minor: mark.minor,
    carried: mark.carried,
  );
}
