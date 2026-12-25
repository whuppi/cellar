/// The encryption layer's opening step: the one doorway to the frozen
/// leftovers reader (`from_1/encrypted_from_1_leftovers.dart`).
library;

import 'package:cellar/src/contract/errors.dart' show IncompatibleStoreError;
import 'package:cellar/src/contract/storage_backend.dart';
import 'package:cellar/src/decorators/encrypted/format/encrypted_format.dart';
import 'package:cellar/src/decorators/encrypted/format/from_1/encrypted_from_1_leftovers.dart';
import 'package:cellar/src/format/mark_law.dart'
    show encryptionOwner, mayRead, mayWrite;
import 'package:cellar/src/rules/key_validation.dart' show encryptedStateKey;

export 'encrypted_format.dart';
export 'from_1/encrypted_from_1_leftovers.dart'
    show decryptTempMarker, isDecryptedTempKey;
export 'from_1/encrypted_from_1_names.dart'
    show bareOriginalSize, isBareEncrypted, isBareName;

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
    throw IncompatibleStoreError(
      key: encryptedStateKey,
      found: mark.version,
      opensOldest: 1,
      opensNewest: encryptedStoreVersion,
    );
  }
  if (mark.version >= encryptedStoreVersion) return true;
  if (!mayWrite(encryptionOwner, mark.writer)) return false;
  final fresh =
      (await inner.listPage('', limit: 1)).entries.isEmpty &&
      (plaintext == null ||
          (await plaintext.listPage('', limit: 1)).entries.isEmpty);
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
