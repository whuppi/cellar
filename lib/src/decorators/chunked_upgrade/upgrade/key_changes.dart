import 'dart:async';

import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/contract/list_page.dart' show isUnreadableInfo;
import 'package:cellar/src/contract/storage_backend.dart';
import 'package:cellar/src/decorators/chunked_upgrade/chunked_key_holds.dart';
import 'package:cellar/src/decorators/chunked_upgrade/chunked_old_objects.dart';

/// Runs a change of one key alone, against this instance and every other.
final class KeyChanges {
  /// Made once by the backend, after the parts it works with.
  KeyChanges({required this._old, required this._reader, required this._holds});
  final StorageBackend _old;
  final OldChunkReader _reader;
  final ChunkedKeyHolds _holds;

  /// Whether a change ran with no lock against other instances.
  bool unsafe = false;

  /// Whether a change of [key] takes its change lock: the key has old records.
  /// Without key locks the key is noted as unsafe, once it has old records.
  ///
  /// A record that cannot be read is an old record all the same. With [strict]
  /// one whose read failed ([ReadError]) is that error: a clean-up that may
  /// wait leaves it for the sweep.
  Future<bool> _changeLocked(String key, {required bool strict}) async {
    try {
      if (await _old.head(_reader.manifestKey(key)) == null) return false;
    } on StorageError catch (error, stack) {
      if (!isUnreadableInfo(error) || (strict && error is ReadError)) {
        Error.throwWithStackTrace(error, stack);
      }
    }
    if (!_holds.offered) unsafe = true;
    return _holds.offered;
  }

  /// Runs [inner] alone with [key]: when the key has old records, under its
  /// change lock, waiting for it. [inner] reads everything again; it never
  /// takes a lock of its own. A caller of this runs in [key]'s door.
  Future<T> aloneWait<T>(String key, Future<T> Function() inner) async {
    if (!await _changeLocked(key, strict: false)) return inner();
    final hold = await _holds.changeWait(key);
    try {
      if (!hold.holds) unsafe = true;
      return await inner();
    } finally {
      await hold.release();
    }
  }

  /// As [aloneWait], but never waits: null when the key's change lock is held
  /// by another, and [inner] does not run.
  Future<T?> aloneNoWait<T>(String key, Future<T> Function() inner) async {
    if (!await _changeLocked(key, strict: true)) return inner();
    final hold = await _holds.changeNoWait(key);
    if (hold == null) return null;
    try {
      if (!hold.holds) unsafe = true;
      return await inner();
    } finally {
      await hold.release();
    }
  }
}
