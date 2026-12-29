/// macOS quirks.
///
/// Backup: Time Machine backs up everything unless a directory carries the
/// sticky exclusion, which [DarwinBackupExclusion] stores in the raw attribute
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
import 'package:cellar/src/backends/file_system/os/shared/darwin/xnu_descriptor_path.dart';
import 'package:cellar/src/backends/file_system/os/shared/darwin/xnu_fcntl_sync.dart';
import 'package:cellar/src/backends/file_system/os/shared/darwin/xnu_numbers.dart';
import 'package:cellar/src/backends/file_system/os/shared/unix/unix_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/shared/unix/unix_numbers.dart';
import 'package:cellar/src/backends/file_system/os/shared/unix/unix_sync.dart';
import 'package:cellar/src/backends/file_system/os/shared/unix/unix_zlib.dart';
import 'package:cellar/src/contract/durability.dart';
import 'package:cellar/src/foundation/crc32.dart';

/// The 61-byte binary plist that macOS's property layer writes to
/// the exclusion attribute, read back with `getxattr` after
/// `CFURLSetResourcePropertyForKey` on macOS.
const List<int> macosExclusionValue = [
  0x62,
  0x70,
  0x6c,
  0x69,
  0x73,
  0x74,
  0x30,
  0x30,
  0x5f,
  0x10,
  0x11,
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
  0x62,
  0x61,
  0x63,
  0x6b,
  0x75,
  0x70,
  0x64,
  0x08,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x01,
  0x01,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x01,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x1c,
];

/// macOS: XNU's numbers and flush calls, and the exclusion's value on macOS.
class MacosFileSystemOs extends UnixFileSystemOs with DarwinBackupExclusion {
  /// Creates a macOS port using [helperIsolate] for synchronous native calls.
  MacosFileSystemOs({super.helperIsolate, super.longCalls});

  @override
  UnixNumbers get numbers => xnuNumbers;

  @override
  List<int> get exclusionValue => macosExclusionValue;

  @override
  Future<HeldFile?> holdOpen(String path) async => null;

  @override
  late final SystemCrc32? systemCrc32 = zlibCrc32('/usr/lib/libz.1.dylib');

  @override
  bool get cacheRootIsCleanedFileByFile => false;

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
