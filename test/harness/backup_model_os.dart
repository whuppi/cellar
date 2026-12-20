// vm-only: extends the OS port, whose default implementation imports dart:io.
import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/posix_file_system_os.dart';

/// The systems whose backup rule the model states.
enum BackupSystem { apple, android, linux, windows }

/// A [FileSystemOs] that models what each system backs up, so a test can ask
/// the need, not the means: [wouldBackUp] says whether a folder would reach the
/// system's backup.
///
/// The rules: Apple backs a folder up unless it carries the exclusion that
/// [excludeFromBackup] set. Android backs up anything outside the folders in
/// [noBackupPlaces]. Linux and Windows have no system backup.
final class BackupModelOs extends PosixFileSystemOs {
  BackupModelOs(this.system, {this.noBackupPlaces = const {}});

  /// The system this model stands for.
  final BackupSystem system;

  /// The folders the system's backup skips on Android.
  final Set<String> noBackupPlaces;

  final Set<String> _excluded = {};

  @override
  Future<bool> excludeFromBackup(String directoryPath) async {
    if (system != BackupSystem.apple) return false;
    _excluded.add(directoryPath);
    return true;
  }

  /// Whether the system's backup would take [folder].
  bool wouldBackUp(String folder) => switch (system) {
    BackupSystem.apple => !_excluded.contains(folder),
    BackupSystem.android => !noBackupPlaces.contains(folder),
    BackupSystem.linux || BackupSystem.windows => false,
  };
}
