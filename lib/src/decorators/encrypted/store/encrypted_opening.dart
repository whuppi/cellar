import 'dart:async';

import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/contract/storage_backend.dart';
import 'package:cellar/src/decorators/encrypted/format/encrypted_format.dart'
    show readEncryptedFormatMark;
import 'package:cellar/src/decorators/encrypted/format/encrypted_ladder.dart'
    show isDecryptedTempKey, runEncryptedOpening;
import 'package:cellar/src/format/mark_law.dart'
    show encryptionOwner, gateRefusal, mayWrite;
import 'package:cellar/src/rules/key_validation.dart'
    show encryptedStateKey, isStateKey;

/// The opening step of the layer: what an older build left in the stores is
/// swept once.
final class EncryptedOpening {
  /// Made once by the backend, after the parts it works with.
  EncryptedOpening({
    required this._inner,
    required this._plaintextStore,
    required this.checkNotDisposed,
  });
  final StorageBackend _inner;
  final StorageBackend? _plaintextStore;

  /// Throws a [StateError] once the backend is disposed.
  final void Function() checkNotDisposed;

  /// What `EncryptedBackend.openingDone` does.
  Future<void> get openingDone => ready();

  /// The opening step's rung runs once per instance.
  Future<void>? opening;

  /// Whether old temp keys are hidden from this instance's listings: true
  /// while the opening rung could not remove every leftover.
  bool hidesOldTemps = false;

  /// The one-time opening step, awaited by every operation. A failure clears
  /// the step so the next operation tries again.
  Future<void> ready() => opening ??= _runOpening();

  /// The format the store was born at: 1 for a store made before 2.0.0 (and for
  /// one with no mark), 2 for a store 2.0.0 made. Set once the opening step has
  /// run, and fixed for the store's life.
  int? _storeBorn;

  /// The store's birth; the opening step must have run.
  int get storeBorn => _storeBorn!;

  Future<void> _runOpening() async {
    try {
      hidesOldTemps = !await runEncryptedOpening(
        inner: _inner,
        plaintext: _plaintextStore,
      );
      _storeBorn = (await readEncryptedFormatMark(_inner)).born;
    } catch (error, stack) {
      opening = null;
      Error.throwWithStackTrace(error, stack);
    }
  }

  /// Whether the first change of this instance has read the mark and found
  /// that this build may write the store.
  bool _writeChecked = false;

  /// Refuses a change when the mark says this build may not write: the change
  /// is refused before it is made, and the mark is read at the first change
  /// only, as the opening reads it.
  Future<void> refuseWrite() async {
    await ready();
    if (_writeChecked) return;
    final mark = await readEncryptedFormatMark(_inner);
    if (!mayWrite(encryptionOwner, mark.writer)) {
      throw gateRefusal(
        owner: encryptionOwner,
        key: encryptedStateKey,
        major: mark.version,
        oldestMajor: 1,
        requiredMinor: mark.writer ?? 0,
        readable: true,
      );
    }
    _writeChecked = true;
  }

  /// Whether [key] is a name an older build left, which no caller sees.
  bool hides(String key) =>
      isStateKey(key) || (hidesOldTemps && isDecryptedTempKey(key));

  /// Refuses a key of the shape an older build's temps have.
  void refuseTempKey(String key) {
    if (isDecryptedTempKey(key)) {
      throw InvalidKeyError(
        key,
        'This key shape belongs to the decrypted temp layout',
      );
    }
  }

  /// Starts the opening step before a stream-returning operation returns. A
  /// disposed backend answers null, and the stream reports the error when it
  /// is listened to.
  Future<void>? forStream() {
    try {
      checkNotDisposed();
      return ready();
    } catch (_) {
      return null;
    }
  }
}
