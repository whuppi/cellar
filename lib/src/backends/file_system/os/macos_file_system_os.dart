/// macOS quirks.
///
/// Backup: Time Machine backs up everything unless a directory carries the
/// sticky exclusion — set via `tmutil addexclusion`, the supported,
/// owner-callable mechanism. (iOS's `kCFURLIsExcludedFromBackupKey`
/// resource property is a concept Time Machine ignores.)
///
/// Flushing: Dart's own `File.flush` is plain `fsync` here, which neither
/// orders a rename after its data on the drive nor reaches the media. So
/// [MacosFileSystemOs.flush] asks for `F_BARRIERFSYNC` at `relaxed` and
/// `F_FULLFSYNC` at `strict`.
library;

import 'dart:io';

import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/posix_flush.dart';
import 'package:cellar/src/backends/file_system/os/posix_lock.dart';
import 'package:cellar/src/core/durability.dart';

/// See library doc — the backup-exclusion and flush overrides.
class MacosFileSystemOs extends DefaultFileSystemOs with AppleStoreFull {
  @override
  PosixLockNumbers get lockNumbers => PosixLockNumbers.apple;

  @override
  Future<void> flush({
    required List<String> files,
    required List<String> folders,
    required Durability level,
  }) => flushPosix(
    files: files,
    folders: folders,
    how: level == Durability.strict
        ? PosixSync.fullFsync
        : PosixSync.barrierFsync,
  );

  @override
  Future<bool> excludeFromBackup(String directoryPath) async {
    final result = await Process.run('tmutil', ['addexclusion', directoryPath]);
    return result.exitCode == 0;
  }
}
