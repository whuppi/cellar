/// A system with no backup exclusion: the three members answer that nothing was
/// excluded and nothing is marked. A class applies it by name, so a system that
/// has an exclusion must say so by applying its own mixin instead.
library;

import 'package:cellar/src/backends/file_system/os/file_system_os.dart';

/// The backup members of a system with no backup exclusion: none is set, none
/// is taken off.
mixin NoBackupExclusion on FileSystemOs {
  @override
  Future<bool> excludeFromBackup(String directoryPath) async => false;

  @override
  Future<void> takeOverBackupExclusion(String directoryPath) async {}

  @override
  Future<void> removeOwnExclusion(String directoryPath) async {}
}
