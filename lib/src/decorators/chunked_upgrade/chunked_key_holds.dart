/// The key locks the chunk layer takes on its old store: the change lock of a
/// key that has old records, and the pins that hold a key's old chunks. Taken
/// through the old store's `keyLocks`. Where the layer has none, `offered` is
/// false and the engine takes no lock.
library;

import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/contract/key_locks.dart';

/// The layer's holds on keys, over one store's [KeyLocks].
final class ChunkedKeyHolds {
  /// The holds over [_locks], or none when it is null.
  ChunkedKeyHolds(this._locks);

  final KeyLocks? _locks;

  /// Whether the old store offers key locks. Callers check this before any
  /// take below.
  bool get offered => _locks != null;

  /// The change lock of [key], exclusive, waiting for the store's lock wait.
  /// A take that cannot wait out the other hold throws `WriteError`.
  Future<KeyLock> changeWait(String key) async {
    final hold = await _locks!.take(
      key,
      KeyLockSpace.change,
      exclusive: true,
      wait: true,
    );
    return hold!;
  }

  /// The change lock of [key], exclusive, or null when another hold is in the
  /// way.
  Future<KeyLock?> changeNoWait(String key) =>
      _locks!.take(key, KeyLockSpace.change, exclusive: true, wait: false);

  /// One shared pin of [key], waiting for the store's lock wait. Answers null
  /// where the store has no locks, and also when the take fails for any reason:
  /// a lock file that cannot be made (a read-only volume, a full disk), or a
  /// wait that ran out. The read then goes on with the local count alone. The
  /// cost: another instance may remove the chunks of the manifest the read
  /// chose, and that read fails with `ObjectNotFoundError`. A read refused
  /// every time on such a volume would be worse than that.
  Future<KeyLock?> pinShared(String key) async {
    final locks = _locks;
    if (locks == null) return null;
    try {
      return await locks.take(
        key,
        KeyLockSpace.pins,
        exclusive: false,
        wait: true,
      );
    } on StorageError {
      return null;
    }
  }

  /// The exclusive pin of [key], without waiting: null when a pin of any
  /// instance holds the key's chunks, and the removal waits for a later try.
  Future<KeyLock?> pinExclusiveNoWait(String key) =>
      _locks!.take(key, KeyLockSpace.pins, exclusive: true, wait: false);
}
