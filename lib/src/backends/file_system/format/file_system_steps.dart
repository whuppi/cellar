/// The filesystem store's schema rungs: version 1 wrote no mark; rung 2
/// takes over a backup exclusion already on the folder without a mark of
/// cellar's, once per store, before the backup setting applies.
///
/// The format number, the mark codec and the refusal live in
/// `file_system_format.dart`.
///
/// Retirement: never (a store any released version wrote opens in every later
/// version).
library;

import 'package:meta/meta.dart';

import 'package:cellar/src/backends/file_system/format/file_system_format.dart';
import 'package:cellar/src/backends/file_system/os/spec_checked_os.dart';
import 'package:cellar/src/backends/file_system/sidecar.dart';
import 'package:cellar/src/format/record_check.dart' show Carried;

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

/// Runs the schema rungs a store below the current version has not run yet.
/// Answers whether the store already carries the current mark, the format the
/// store was born at and the minor its mark records. A read-only open runs the
/// rungs' side effects (the backup exclusion takeover) but writes no mark: the
/// first write through the store writes it.
Future<({bool marked, int born, int minor, Carried carried})>
runFileSystemSchemaRungs({
  required SpecCheckedFileSystemOs os,
  required String folder,
  required String reservedFolder,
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
  for (final to in fileSystemSchemaRungVersions) {
    if (to <= version) continue;
    if (to == 2) {
      await os.takeOverBackupExclusion(folder);
      fileSystemSchemaRungLog.add('to:2');
    }
  }
  // A read-only open runs the rung's side effects and changes no file; the
  // first write through the store writes the mark.
  return (
    marked: false,
    born: mark.born,
    minor: mark.minor,
    carried: mark.carried,
  );
}
