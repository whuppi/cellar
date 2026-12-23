/// iOS quirk: everything under the app sandbox is uploaded to iCloud
/// backup unless the item carries the exclusion resource property. The
/// supported mechanism is `NSURLIsExcludedFromBackupKey`; cellar stores it in
/// its raw attribute `com.apple.metadata:com_apple_backup_excludeItem` with the
/// 22 ASCII bytes `com.apple.MobileBackup`, which is the value the property
/// layer writes on the iOS 27.2 simulator (read back with `getxattr` after
/// `CFURLSetResourcePropertyForKey`), and reads it back through that property
/// layer. The deprecated raw attribute whose *name* is `com.apple.MobileBackup`
/// is not used and must never come back; the string is only the value of the
/// metadata attribute.
///
/// The call and its read-back are [AppleBackupExclusion], which macOS shares.
/// Tests and the integration smoke assert it on the real runtime.
///
/// Flushing is Apple's, as on macOS: `F_BARRIERFSYNC` at `relaxed` and
/// `F_FULLFSYNC` at `strict`.
library;

import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/shared/darwin/darwin_backup_exclusion.dart';
import 'package:cellar/src/backends/file_system/os/shared/unix/unix_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/shared/unix/unix_flock.dart';
import 'package:cellar/src/backends/file_system/os/shared/unix/unix_sync.dart';
import 'package:cellar/src/contract/durability.dart';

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
