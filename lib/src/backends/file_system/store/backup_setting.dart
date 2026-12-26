import 'dart:async';

import 'package:cellar/src/backends/file_system/store/commit_gate.dart';
import 'package:cellar/src/backends/file_system/store/store_context.dart';
import 'package:cellar/src/contract/storage_notice.dart';
import 'package:cellar/src/foundation/callbacks.dart';

/// Whether the system's backup takes the bucket's folder.
final class BackupSetting {
  /// Made once by the backend, after the parts it works with.
  BackupSetting({
    required this._context,
    required this._gate,
    required this._excludeFromBackup,
  });
  final StoreContext _context;
  final CommitGate _gate;

  final bool _excludeFromBackup;
  bool _backupSettingApplied = false;

  /// Apply the backup setting to the folder, once the setting has run: excluded
  /// when `excludeFromBackup` is true, and only cellar's own exclusion taken
  /// off when it is false. Called from the opening step and from the first
  /// write, which creates the folder when the setting excludes it. Idempotent.
  ///
  /// The backup flag never fails a write: a failed exclusion or removal is
  /// told through `onNotice`, and a failed removal leaves the flag unset so
  /// the next operation and the next open try again. When a folder cannot be
  /// kept out of backup, `onNotice` says so once, because the system backs the
  /// bucket up anyway; when cellar's own exclusion cannot be taken off, the
  /// notice names the failure and the folder stays excluded.
  Future<void> ensure() async {
    if (_backupSettingApplied) return;
    // A build that may not change the store leaves the folder's attributes
    // as they are, and the setting is applied by a build that may.
    final change = await _gate.mayFillOrNull();
    if (change == null) return;

    if (_excludeFromBackup) {
      var excluded = false;
      // An OS with no backup exclusion has nothing to retry; the notice below
      // tells the caller once.
      _backupSettingApplied = true;
      try {
        await change.os.createFolder(_context.baseDir);
        excluded = await change.os.excludeFromBackup(_context.baseDir);
      } catch (_) {
        excluded = false;
      }
      if (!excluded) {
        tell(
          () => _context.onNotice?.call(
            StorageNotice(
              'cellar: this system cannot keep the bucket at ${_context.os.systemPath(_context.baseDir)} out of its '
              'backup, so the system may back it up',
            ),
          ),
        );
      }
    } else {
      try {
        await change.os.removeOwnExclusion(_context.baseDir);
        _backupSettingApplied = true;
      } catch (error) {
        tell(
          () => _context.onNotice?.call(
            StorageNotice(
              'cellar: could not return the bucket at ${_context.os.systemPath(_context.baseDir)} to the system\'s '
              'backup: $error',
            ),
          ),
        );
      }
    }
  }

  /// Apply the backup setting as the bucket opens, so a changed setting holds
  /// from the open and not from the next write. A folder that does not exist
  /// yet is left to its first write, which applies the setting.
  Future<void> applyAtOpen() async {
    if (!await _context.os.folderExists(_context.baseDir)) return;
    await ensure();
  }
}
