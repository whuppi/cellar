import 'dart:async';

import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/store/commit_gate.dart';
import 'package:cellar/src/backends/file_system/store/store_context.dart';
import 'package:cellar/src/backends/file_system/store/store_paths.dart';
import 'package:cellar/src/contract/storage_notice.dart';
import 'package:cellar/src/foundation/callbacks.dart';

/// The write temps an earlier build left, which name no owner whose lock could
/// tell that their write is over.
final class OlderTemps {
  /// Made once by the sweep that meets them.
  OlderTemps({
    required this._context,
    required this._gate,
    required this._paths,
  });
  final StoreContext _context;
  final CommitGate _gate;
  final StorePaths _paths;

  /// Removes the write temp at [path] of an earlier build: the object of its key
  /// is whole or absent beside it, so it is a write that never ended. Where that
  /// build deleted the object first ([FileSystemOs.olderWriteDeletedFirst]), a
  /// temp with no object beside it may be the only copy: it stays, and the
  /// answer is false.
  Future<bool> remove(MayChange change, String path) async {
    final key = _paths.keyOfOlderTemp(path);
    if (key == null && _context.os.olderWriteDeletedFirst) return false;
    final release = _context.os.lockSupported
        ? await _gate.holdStripeIfFree(key ?? '', alreadyHeld: change.stripes)
        : () async {};
    if (release == null) return false;
    try {
      if (_context.os.olderWriteDeletedFirst &&
          !await _context.os.fileExists(_paths.file(key!))) {
        return false;
      }
      await change.os.deleteFile(path);
      return true;
    } finally {
      await release();
    }
  }

  /// Tells of the temps of [remove] that stay, once for each opening.
  void tellOfOnlyCopies(List<String> stayed) {
    if (stayed.isEmpty) return;
    final path = stayed.first;
    final key = _paths.keyOfOlderTemp(path);
    final more = stayed.length > 1 ? ' (one of ${stayed.length})' : '';
    tell(
      () => _context.onNotice?.call(
        StorageNotice(
          'cellar: a file an earlier build left that may be the only copy of an '
          'object stays: ${_context.os.systemPath(path)}$more'
          '${key == null ? '' : ', written for the key "$key"'}',
        ),
      ),
    );
  }
}
