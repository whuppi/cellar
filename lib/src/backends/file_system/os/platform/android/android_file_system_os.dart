/// Android quirks.
///
/// The cache folder is the app's cache directory, which the system may clear
/// file by file when the device is short of space.
library;

import 'package:cellar/src/backends/file_system/os/shared/unix/unix_file_system_os.dart';

/// Android: the system clears the app's cache folder file by file.
class AndroidFileSystemOs extends PosixFileSystemOs {
  /// The system clears the app's cache folder file by file when short of
  /// space.
  @override
  bool get cacheRootIsCleanedFileByFile => true;
}
