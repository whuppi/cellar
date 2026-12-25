import 'package:cellar/src/backends/file_system/format/file_system_names.dart'
    as fsnames;
import 'package:cellar/src/rules/reserved_key_names.dart'
    show sidecarSuffix, tombstoneSuffix, writeTempSuffix;

/// Tells a name an earlier build gave from one of this build, by the name
/// alone.
abstract final class PlainNames {
  /// The name of the body whose sidecar is [sidecar].
  static String bodyOf(String sidecar) =>
      sidecar.substring(0, sidecar.length - sidecarSuffix.length);

  /// Whether [name] is a sidecar's.
  static bool isSidecar(String name) => name.endsWith(sidecarSuffix);

  /// A dot name that is no record: a stranger the rung does not touch.
  static bool isStranger(String name) =>
      name.startsWith('.') && !fsnames.isRecordName(name);

  /// Whether the folder [name] is a stranger's, which the rung neither enters nor
  /// renames: any dot name, since a record is a file.
  static bool isStrangerFolder(String name) => name.startsWith('.');

  /// A non-final piece of a split name: a folder whose name ends in the split
  /// marker.
  static bool isPiece(String name) => name.endsWith('!-');

  /// A write temp, a tombstone or a stranger: never renamed.
  static bool isLeftAlone(String name) =>
      isStranger(name) ||
      name.contains(writeTempSuffix) ||
      name.contains(tombstoneSuffix);

  /// Whether the format gives [name] to a segment, or it is one of the bucket's
  /// records. A segment is asked and not a whole key: a record under a folder
  /// is a segment that starts with an escaped dot, which alone would be no key.
  static bool isNamed(String name) =>
      fsnames.segmentOf([name]) != null || fsnames.isRecordName(name);

  /// Whether the file [name] is a plain body: a name no key's segment gives.
  static bool isPlainFile(String name) =>
      !isSidecar(name) && !isLeftAlone(name) && !isNamed(name);

  /// Whether the sidecar [name] is plain with no body beside it: its body is
  /// the name of no key.
  static bool isPlainOrphanSidecar(String name) {
    if (isLeftAlone(name)) return false;
    return !isNamed(bodyOf(name));
  }

  /// Whether the folder [name] is plain: its segment is no key's.
  static bool isPlainFolder(String name) =>
      !isStrangerFolder(name) &&
      !isLeftAlone(name) &&
      fsnames.segmentOf([name]) == null;
}
