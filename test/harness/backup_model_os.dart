// vm-only: extends the OS port, whose default implementation imports dart:io.
import 'dart:io';

import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/platform/linux/linux_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/platform/windows/windows_file_system_os.dart';

import 'host_win32_calls.dart';

/// The systems whose backup rule the model states.
enum BackupSystem { apple, android, linux, windows }

/// A [FileSystemOs] that models what each system backs up, so a test can ask
/// the need, not the means: [wouldBackUp] says whether a folder would reach the
/// system's backup.
///
/// The rules: Apple backs a folder up unless it carries the exclusion that
/// [excludeFromBackup] set. Android backs up anything outside the folders in
/// `noBackupPlaces`. Linux and Windows have no system backup.
abstract interface class BackupModelOs implements FileSystemOs {
  factory BackupModelOs(
    BackupSystem system, {
    Set<String> noBackupPlaces = const {},
  }) => Platform.isWindows
      ? _WindowsBackupModelOs(system, noBackupPlaces)
      : _PosixBackupModelOs(system, noBackupPlaces);

  /// Whether the system's backup would take [folder].
  bool wouldBackUp(String folder);
}

mixin _BackupModel on FileSystemOs {
  BackupSystem get system;
  Set<String> get noBackupPlaces;
  final Set<String> _excluded = {};

  @override
  Future<bool> excludeFromBackup(String directoryPath) async {
    if (system != BackupSystem.apple) return false;
    _excluded.add(baseOf(directoryPath));
    return true;
  }

  bool wouldBackUp(String folder) => switch (system) {
    BackupSystem.apple => !_excluded.contains(baseOf(folder)),
    BackupSystem.android =>
      !noBackupPlaces.map(baseOf).contains(baseOf(folder)),
    BackupSystem.linux || BackupSystem.windows => false,
  };
}

final class _PosixBackupModelOs extends LinuxFileSystemOs
    with _BackupModel
    implements BackupModelOs {
  _PosixBackupModelOs(this.system, this.noBackupPlaces);

  @override
  final BackupSystem system;
  @override
  final Set<String> noBackupPlaces;
}

final class _WindowsBackupModelOs extends WindowsFileSystemOs
    with _BackupModel
    implements BackupModelOs {
  _WindowsBackupModelOs(this.system, this.noBackupPlaces)
    : super(calls: hostWin32Calls());

  @override
  final BackupSystem system;
  @override
  final Set<String> noBackupPlaces;
}
