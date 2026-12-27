import 'dart:async';

import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/contract/storage_backend.dart';
import 'package:cellar/src/decorators/encrypted/format/encrypted_format.dart'
    show
        EncryptedFormatMark,
        encryptedStoreVersion,
        readEncryptedFormatMark,
        writeEncryptedFormatMark,
        writeMergedFormatMark;
import 'package:cellar/src/decorators/encrypted/format/encrypted_ladder.dart'
    show isDecryptedTempKey, provenFresh, runEncryptedOpening;
import 'package:cellar/src/decorators/encrypted/sealed/cipher_self_test.dart';
import 'package:cellar/src/decorators/encrypted/store/opening_door.dart';
import 'package:cellar/src/encryption/seal_cipher.dart';
import 'package:cellar/src/format/mark_law.dart'
    show buildMinorOf, encryptionOwner, gateRefusal, mayWrite;
import 'package:cellar/src/rules/error_rekeying.dart';
import 'package:cellar/src/rules/key_validation.dart'
    show encryptedStateKey, isStateKey;

/// The opening step of the layer: what an older build left in the stores is
/// swept once, and the decrypted files of instances that are gone go from the
/// plaintext store.
final class EncryptedOpening {
  /// Made once by the backend, after the parts it works with.
  EncryptedOpening({
    required this._inner,
    required this._plaintextStore,
    required this._ciphers,
    required this.checkNotDisposed,
  });
  final StorageBackend _inner;
  final StorageBackend? _plaintextStore;
  final List<SealCipher> _ciphers;

  /// The two stores as the opening step reaches them: through a door that
  /// [dispose] shuts.
  late final OpeningDoor _innerDoor = OpeningDoor(_inner);
  late final OpeningDoor? _plaintextDoor = switch (_plaintextStore) {
    null => null,
    final store => OpeningDoor(store),
  };

  /// Ends an opening step that still runs: it begins no further call of a store.
  /// It is not waited for, since a store may hold its call for ever, and an
  /// open that a dispose cuts ends all the same.
  void dispose() {
    _innerDoor.dispose().ignore();
    _plaintextDoor?.dispose().ignore();
  }

  /// Throws a [StateError] once the backend is disposed.
  final void Function() checkNotDisposed;

  /// What `EncryptedBackend.openingDone` does.
  Future<void> get openingDone => ready('');

  /// The opening step's rung runs once per instance.
  Future<void>? opening;

  /// Whether old temp keys are hidden from this instance's listings: true
  /// while the opening rung could not remove every leftover.
  bool hidesOldTemps = false;

  /// The one-time opening step, awaited by every operation, for a call on
  /// [key], a key or a prefix. A failure names [key] and clears the step, so
  /// the next operation tries again.
  Future<void> ready(String key) =>
      _naming(key, () => opening ??= _runOpening());

  /// Runs [body], work on the layer's own records for a call on [key]. A
  /// failure of the store names [key], since a caller never used the key of
  /// such a record. An error about the mark itself keeps the mark's key.
  Future<T> _naming<T>(String key, Future<T> Function() body) async {
    try {
      return await body();
    } on StorageError catch (error, stack) {
      final ofTheMark =
          error is CorruptedRecordError || error is IncompatibleStoreError;
      Error.throwWithStackTrace(ofTheMark ? error : rekeyed(error, key), stack);
    }
  }

  /// The format the store was born at: 1 for a store made before 2.0.0 (and for
  /// one with no mark), 2 for a store 2.0.0 made. Set once the opening step has
  /// run, and fixed for the store's life.
  int? _storeBorn;

  /// The store's birth; the opening step must have run.
  int get storeBorn => _storeBorn!;

  Future<void> _runOpening() async {
    try {
      // Before the store is read or written with a cipher that does not work.
      for (final cipher in _ciphers) {
        await selfTestCipher(cipher);
      }
      final complete = await runEncryptedOpening(
        inner: _innerDoor,
        plaintext: _plaintextDoor,
      );
      hidesOldTemps = !complete;
      checkNotDisposed();
      await _sweepPlaintext();
      final mark = await readEncryptedFormatMark(_innerDoor);
      // The rung ran to its end but its mark write did not land: the mark is
      // owed, and the first change writes it.
      if (complete &&
          mark.version < encryptedStoreVersion &&
          mayWrite(encryptionOwner, mark.writer)) {
        _owe(mark.present ? mark : null);
      }
      _storeBorn = mark.born;
    } catch (error, stack) {
      opening = null;
      Error.throwWithStackTrace(error, stack);
    }
  }

  /// Removes the decrypted files that instances which are gone left in the
  /// plaintext store. That store runs its own opening step at its first
  /// operation, and without this one its first operation is the next
  /// `materialize`, which an application may never call.
  ///
  /// A failure fails no call here: the bucket's own objects are whole, and most
  /// callers never decrypt into a file. The layer's `capabilities.leftovers`
  /// sweeps the store again, and that sweep reports its error.
  Future<void> _sweepPlaintext() async {
    try {
      await _plaintextStore?.capabilities.leftovers?.sweep();
    } on Object {
      // The next sweep asks again and names the error.
    }
  }

  /// Whether a mark is owed: the layer must write it before its next change.
  bool _owes = false;

  /// The mark as it stood when it became owed, or null when there was none.
  EncryptedFormatMark? _owedFacts;

  /// Owes the encryption mark as the store holds it now, for a call on [key]
  /// that is about to remove it.
  Future<void> oweAsStored(String key) async {
    final mark = await _naming(key, () => readEncryptedFormatMark(_inner));
    _owe(mark.present ? mark : null);
  }

  /// Owes the encryption mark, [facts] being the mark as it stood (null when
  /// none). A change writes it first, see [ensureMark].
  void _owe(EncryptedFormatMark? facts) {
    _owes = true;
    _owedFacts = facts;
  }

  /// Writes the owed mark, if one is owed, before a change of [key]. A mark
  /// another instance wrote meanwhile is merged with the owed facts, never
  /// replaced by them, so a later build's gates survive an older build that
  /// opened meanwhile. Throws a [WriteError] when the mark cannot be written,
  /// and the owed mark stays owed.
  Future<void> ensureMark(String key) async {
    if (_owes) await _naming(key, _writeOwedMark);
  }

  Future<void> _writeOwedMark() async {
    for (var attempt = 1; ; attempt++) {
      final found = await readEncryptedFormatMark(_inner);
      final owed = _owedFacts;
      try {
        if (!found.present) {
          final fresh =
              owed == null && await provenFresh(_inner, _plaintextStore);
          await writeEncryptedFormatMark(
            _inner,
            existing: owed,
            fresh: fresh,
            afterClear: true,
            mustLand: true,
          );
        } else if (owed != null || !_isCurrent(found)) {
          await writeMergedFormatMark(
            _inner,
            found: found,
            owed: owed,
            buildMinor: buildMinorOf(encryptionOwner),
          );
        }
      } on PreconditionFailedError catch (_, stack) {
        // The mark changed since it was read: read it again and merge again.
        if (attempt >= _markAttempts) {
          Error.throwWithStackTrace(
            const WriteBusyError(
              encryptedStateKey,
              cause: 'the encryption mark kept changing',
            ),
            stack,
          );
        }
        continue;
      }
      _settle();
      _storeBorn = (await readEncryptedFormatMark(_inner)).born;
      return;
    }
  }

  /// How many times the owed mark is merged when the mark changes under it.
  static const int _markAttempts = 3;

  bool _isCurrent(EncryptedFormatMark mark) =>
      mark.present && mark.version >= encryptedStoreVersion;

  void _settle() {
    _owes = false;
    _owedFacts = null;
  }

  /// Whether the first change of this instance has read the mark and found
  /// that this build may write the store.
  bool _writeChecked = false;

  /// Refuses a change of [key] when the mark says this build may not write: the
  /// change is refused before it is made, and the mark is read at the first
  /// change only, as the opening reads it. A mark owed is written before the
  /// change.
  Future<void> refuseWrite(String key) async {
    await ready(key);
    if (!_writeChecked) {
      final mark = await _naming(key, () => readEncryptedFormatMark(_inner));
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
    await ensureMark(key);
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
  /// is listened to. A failed opening is reported there too, and only there: a
  /// stream that is listened to late, or never, leaves no uncaught error.
  Future<void>? forStream(String key) {
    try {
      checkNotDisposed();
      return ready(key)..ignore();
    } catch (_) {
      return null;
    }
  }
}
