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
/// The call and its read-back are [DarwinBackupExclusion], which macOS shares.
/// Tests and the integration smoke assert it on the real runtime.
///
/// Flushing is Apple's, as on macOS: `F_BARRIERFSYNC` at `relaxed` and
/// `F_FULLFSYNC` at `strict`.
library;

import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/shared/darwin/darwin_backup_exclusion.dart';
import 'package:cellar/src/backends/file_system/os/shared/darwin/xnu_descriptor_path.dart';
import 'package:cellar/src/backends/file_system/os/shared/darwin/xnu_fcntl_sync.dart';
import 'package:cellar/src/backends/file_system/os/shared/darwin/xnu_numbers.dart';
import 'package:cellar/src/backends/file_system/os/shared/unix/unix_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/shared/unix/unix_numbers.dart';
import 'package:cellar/src/backends/file_system/os/shared/unix/unix_sync.dart';
import 'package:cellar/src/backends/file_system/os/shared/unix/unix_zlib.dart';
import 'package:cellar/src/contract/durability.dart';
import 'package:cellar/src/foundation/crc32.dart';

/// The 22 ASCII bytes `com.apple.MobileBackup` that iOS's property layer
/// writes to the exclusion attribute, read back with `getxattr` after
/// `CFURLSetResourcePropertyForKey` on the iOS 27.2 simulator.
const List<int> iosExclusionValue = [
  0x63,
  0x6f,
  0x6d,
  0x2e,
  0x61,
  0x70,
  0x70,
  0x6c,
  0x65,
  0x2e,
  0x4d,
  0x6f,
  0x62,
  0x69,
  0x6c,
  0x65,
  0x42,
  0x61,
  0x63,
  0x6b,
  0x75,
  0x70,
];

/// iOS: XNU's numbers and flush calls, and the exclusion's value on iOS.
class IosFileSystemOs extends UnixFileSystemOs with DarwinBackupExclusion {
  /// Creates an iOS port using [helperIsolate] for synchronous native calls.
  IosFileSystemOs({super.helperIsolate, super.longCalls});

  @override
  UnixNumbers get numbers => xnuNumbers;

  @override
  List<int> get exclusionValue => iosExclusionValue;

  @override
  Future<HeldFile?> holdOpen(String path) async => null;

  @override
  late final SystemCrc32? systemCrc32 = zlibCrc32('/usr/lib/libz.1.dylib');

  @override
  bool get cacheRootIsCleanedFileByFile => true;

  @override
  Future<String?> pathOfDescriptor(int descriptor) async =>
      xnuPathOfDescriptor(descriptor);

  /// `F_BARRIERFSYNC` orders the writes of one device and puts none on the
  /// media.
  @override
  Future<bool> keepsOrder(String first, {required String? then}) async =>
      then != null &&
      await onOneDevicePosix(
        first,
        then,
        numbers.errno,
        helperIsolate: helperIsolatePort,
      );

  @override
  Future<void> flush({
    required List<String> files,
    required List<String> folders,
    required Durability level,
  }) {
    final errno = numbers.errno;
    return flushPosix(
      files: files,
      folders: folders,
      how: level == Durability.strict
          ? UnixSync.fullFsync
          : UnixSync.barrierFsync,
      errno: errno,
      syncPath: (path, how) => xnuSyncPath(path, how, errno),
      helperIsolate: helperIsolatePort,
    );
  }
}
