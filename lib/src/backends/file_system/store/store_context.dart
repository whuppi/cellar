import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/kept_names_os.dart';
import 'package:cellar/src/backends/file_system/os/spec_checked_os.dart';
import 'package:cellar/src/contract/capabilities/stored_bytes.dart';
import 'package:cellar/src/contract/durability.dart';
import 'package:cellar/src/contract/storage_notice.dart';
import 'package:cellar/src/foundation/crc32.dart';

/// What every part of one store reads: where the store is, how it was asked to
/// behave, and the disk it lies on. Nothing here changes after the backend is
/// made, except that the backend is disposed.
final class StoreContext {
  /// Made once by the backend, before every part.
  StoreContext({
    required FileSystemOs port,
    required this.baseDir,
    required this.durability,
    required this.checksum,
    required this.verifyReads,
    required this.lockWait,
    required this.onNotice,
    required this.checkNotDisposed,
    required this.checkNotStopped,
    required this._isDisposed,
  }) : kept = KeptNamesOs(port, durability: durability) {
    os = SpecCheckedFileSystemOs(kept, base: baseDir);
  }

  /// The bucket's folder.
  final String baseDir;

  /// What a power cut may take back from a write.
  final Durability durability;

  /// Whether every object is stored with the CRC-32 of its body.
  final bool checksum;

  /// Whether a whole read is checked against the checksum of the object.
  final bool verifyReads;

  /// How long a commit waits for a lock another instance holds.
  final Duration lockWait;

  /// Hears what the app should know and no operation fails for.
  final void Function(StorageNotice notice)? onNotice;

  /// Throws a [StateError] once the backend is disposed.
  final void Function() checkNotDisposed;

  /// Throws a [StateError] once dispose has returned, so a call that was in
  /// flight when dispose began may still reach its commit point before that.
  final void Function() checkNotStopped;

  final bool Function() _isDisposed;

  /// Whether the backend is disposed.
  bool get isDisposed => _isDisposed();

  /// A checksum of no bytes yet, summed by the system where it can.
  Crc32 newCrc32() => Crc32(os.systemCrc32);

  /// The names an earlier build left plain that could not be renamed, read and
  /// deleted under their old spelling until a later open renames them.
  final KeptNamesOs kept;

  /// The disk: every call of every part goes through it.
  late final SpecCheckedFileSystemOs os;

  /// What this backend says about the stored bytes of its objects. Each report
  /// is made inside the queue of the key it names, at its commit point.
  final StoredBytesEmitter reports = StoredBytesEmitter();
}
