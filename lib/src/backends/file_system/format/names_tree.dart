import 'dart:io' show FileSystemException;

import 'package:cellar/src/backends/file_system/file_system_paths.dart'
    show nameOf;
import 'package:cellar/src/backends/file_system/format/file_system_names.dart'
    as fsnames;
import 'package:cellar/src/backends/file_system/format/plain_names.dart';
import 'package:cellar/src/backends/file_system/os/file_system_os.dart'
    show FolderEntry, isGoneNow;
import 'package:cellar/src/backends/file_system/os/spec_checked_os.dart';
import 'package:cellar/src/contract/durability.dart';
import 'package:cellar/src/backends/file_system/store/commit_gate.dart'
    show MayChange;

/// The folders of keys on the disk, by the pieces of their names: found, made
/// and walked.
final class NamesTree {
  /// The tree of one rung.
  NamesTree({required this.os, required this.durability});

  /// The operating system behind the format's door.
  final SpecCheckedFileSystemOs os;

  /// What a power cut may take back from a folder made here.
  final Durability durability;

  /// Whether a folder was gone when it was listed: what it held was not seen.
  bool vanished = false;

  /// The folders of [src] that a phase walks into, each with the folder its
  /// content goes to under [dst]; a folder that is in place goes to itself.
  Future<List<({String src, String dst})>> children(
    String src,
    String dst,
  ) async {
    final children = <({String src, String dst})>[];
    for (final sub in await foldersOf(src)) {
      if (src == dst && !sub.plain) {
        children.add((src: sub.path, dst: sub.path));
        continue;
      }
      final to = await existingFolder(dst, sub.pieces);
      if (to != null) children.add((src: sub.path, dst: to));
    }
    return children;
  }

  /// The folders of keys in [dir]. A split name is one folder: its path runs
  /// through its pieces, so what lies in it is walked like any other content.
  Future<List<({String path, List<String> pieces, bool plain})>> foldersOf(
    String dir, [
    List<String> before = const [],
  ]) async {
    final folders = <({String path, List<String> pieces, bool plain})>[];
    for (final entry in await list(dir)) {
      if (entry.isFile) continue;
      final name = nameOf(entry.path);
      final path = '$dir/$name';
      final names = [...before, name];
      if (PlainNames.isPiece(name)) {
        folders.addAll(await foldersOf(path, names));
      } else if (before.isNotEmpty) {
        if (fsnames.segmentOf(names) != null) {
          folders.add((path: path, pieces: names, plain: false));
        }
      } else if (!PlainNames.isStrangerFolder(name)) {
        final plain = PlainNames.isPlainFolder(name);
        folders.add((
          path: path,
          pieces: plain ? fsnames.pathOf(name) : names,
          plain: plain,
        ));
      }
    }
    return folders;
  }

  /// The folder [pieces] makes under [dir], created where it is missing. Each
  /// folder created is flushed before anything is renamed into it, so its name
  /// is on the disk first.
  Future<String> folderFor(
    MayChange change,
    String dir,
    List<String> pieces,
  ) async {
    var current = dir;
    for (final piece in pieces) {
      final next = '$current/$piece';
      if (await os.fileExists(next)) {
        throw FileSystemException('a file holds the name', next);
      }
      if (!await os.folderExists(next)) {
        await change.os.createFolder(next);
        await os.flush(files: const [], folders: [current], level: durability);
      }
      current = next;
    }
    return current;
  }

  /// The folder [pieces] names under [dir], or null when one of them is
  /// missing.
  Future<String?> existingFolder(String dir, List<String> pieces) async {
    var current = dir;
    for (final piece in pieces) {
      current = [current, piece].join('/');
      if (!await os.folderExists(current)) return null;
    }
    return current;
  }

  /// The entries of [dir], none when it is gone.
  Future<List<FolderEntry>> list(String dir) async {
    final listed = await os.listFolder(dir, recursive: false).toList();
    if (listed.isEmpty && await isGoneNow(os, dir)) vanished = true;
    return listed;
  }
}
