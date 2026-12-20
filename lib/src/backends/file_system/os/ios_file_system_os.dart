/// iOS quirk: everything under the app sandbox is uploaded to iCloud
/// backup unless the item carries the exclusion resource property. The
/// supported mechanism is `NSURLIsExcludedFromBackupKey`, set here
/// through its C face — `CFURLSetResourcePropertyForKey` with
/// `kCFURLIsExcludedFromBackupKey` — via dart:ffi (the sandbox forbids
/// spawning an `xattr` CLI, and the raw `com.apple.MobileBackup` xattr
/// was deprecated in iOS 5.1 with an explicit removal warning; do not
/// regress to it).
///
/// The call and its read-back are [AppleBackupExclusion], which macOS shares.
/// Tests and the integration smoke assert it on the real runtime.
///
/// Flushing is Apple's, as on macOS: `F_BARRIERFSYNC` at `relaxed` and
/// `F_FULLFSYNC` at `strict`.
library;

import 'package:cellar/src/backends/file_system/os/apple_backup_exclusion.dart';
import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/posix_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/posix_flush.dart';
import 'package:cellar/src/backends/file_system/os/posix_lock.dart';
import 'package:cellar/src/core/durability.dart';

/// See library doc — the backup-exclusion override.
class IosFileSystemOs extends PosixFileSystemOs
    with AppleStoreFull, AppleBackupExclusion {
  @override
  PosixLockNumbers get lockNumbers => PosixLockNumbers.apple;

  @override
  bool get cacheRootIsCleanedFileByFile => true;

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
}
