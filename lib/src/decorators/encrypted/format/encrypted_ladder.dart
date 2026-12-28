/// The encryption layer's opening step: the one doorway to the frozen
/// leftovers reader (`from_1/encrypted_from_1_leftovers.dart`).
library;

import 'package:cellar/src/contract/storage_backend.dart';
import 'package:cellar/src/decorators/encrypted/format/encrypted_format.dart';
import 'package:cellar/src/decorators/encrypted/format/from_1/encrypted_from_1_leftovers.dart';
import 'package:cellar/src/format/mark_law.dart'
    show encryptionOwner, gateRefusal, mayRead, mayWrite;
import 'package:cellar/src/rules/key_validation.dart'
    show encryptedStateKey, isStateKey;

export 'encrypted_format.dart';
export 'from_1/encrypted_from_1_leftovers.dart'
    show decryptTempMarker, isDecryptedTempKey;
export 'from_1/encrypted_from_1_names.dart'
    show bareOriginalSize, isBareEncrypted, isBareName;

/// Whether the stores [inner] and [plaintext] hold nothing but cellar's own
/// state records. A complete walk decides it: a first page can be empty while
/// its cursor is not null, so an empty page proves nothing. Born 2 is written
/// only on this proof; anything else is born 1 (see the encryption mark's spec).
Future<bool> provenFresh(
  StorageBackend inner,
  StorageBackend? plaintext,
) async {
  if (!await _holdsOnlyState(inner)) return false;
  return plaintext == null || await _holdsOnlyState(plaintext);
}

Future<bool> _holdsOnlyState(StorageBackend store) async {
  await for (final entry in store.walk('')) {
    if (!isStateKey(entry.key)) return false;
  }
  return true;
}

/// Runs the encryption layer's rungs on [inner] and its [plaintext] store.
/// Answers true when the store is marked current, and false when a leftover
/// could not be removed, so the caller hides old temp keys from its listings
/// and the next open runs the rung again.
Future<bool> runEncryptedOpening({
  required StorageBackend inner,
  StorageBackend? plaintext,
}) async {
  final mark = await readEncryptedFormatMark(inner);
  if (!mayRead(encryptionOwner, mark.reader)) {
    throw gateRefusal(
      owner: encryptionOwner,
      key: encryptedStateKey,
      major: mark.version,
      oldestMajor: 1,
      requiredMinor: mark.reader ?? 0,
      readable: false,
    );
  }
  if (mark.version >= encryptedStoreVersion) return true;
  if (!mayWrite(encryptionOwner, mark.writer)) return false;
  final fresh = await provenFresh(inner, plaintext);
  final complete = await removeEncryptedFrom1Leftovers(
    inner: inner,
    plaintext: plaintext,
  );
  if (!complete) return false;
  await writeEncryptedFormatMark(
    inner,
    existing: mark.present ? mark : null,
    fresh: fresh,
  );
  return true;
}
