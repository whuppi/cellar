/// macOS quirks.
///
/// Backup: Time Machine backs up everything unless a directory carries the
/// sticky exclusion, which [AppleBackupExclusion] stores in the raw attribute
/// `com.apple.metadata:com_apple_backup_excludeItem` with the 61-byte plist the
/// property layer writes; that is the attribute `tmutil addexclusion` writes.
///
/// Flushing: Dart's own `File.flush` is plain `fsync` here, which neither
/// orders a rename after its data on the disk nor reaches the media. So
/// [MacosFileSystemOs.flush] asks for `F_BARRIERFSYNC` at `relaxed` and
/// `F_FULLFSYNC` at `strict`.
library;

import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/shared/darwin/darwin_backup_exclusion.dart';
import 'package:cellar/src/backends/file_system/os/shared/unix/unix_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/shared/unix/unix_flock.dart';
import 'package:cellar/src/backends/file_system/os/shared/unix/unix_sync.dart';
import 'package:cellar/src/contract/durability.dart';

/// See library doc — the backup-exclusion and flush overrides.
class MacosFileSystemOs extends PosixFileSystemOs
    with AppleStoreFull, AppleBackupExclusion {
  /// Creates a macOS port using [nativeIo] for synchronous native calls.
  MacosFileSystemOs({super.nativeIo});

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
    nativeIo: nativeIoPort,
  );
}
