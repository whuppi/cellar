// This file reads one released format. Its fixtures prove it; a change must
// keep every fixture of its format passing.
/// The frozen sweep of what version 1.0.0 left in an encrypted store:
/// decrypted cache entries in the plaintext store, named
/// `<escaped key>.dec.<microseconds>-<size>` with the source `decrypt-cache`,
/// and decrypted temp objects named
/// `<key>.__decrypted.<microseconds>-<counter>` with the source
/// `decrypt-fresh`, or with no metadata at all, in the bucket or the plaintext
/// store. It handles only
/// those old shapes and never writes the current mark.
///
/// Retirement: never (a store any released version wrote opens in every
/// later version).
library;

import 'package:cellar/src/contract/errors.dart' show StorageError;
import 'package:cellar/src/contract/storage_backend.dart';

/// Reserved marker of the decrypted temps version 1.0.0 wrote into the bucket.
const String decryptTempMarker = '.__decrypted.';

/// The shape of a version 1.0.0 temp's key: the marker, then the time in
/// microseconds, a dash and the counter.
final RegExp _versionOneTemp = RegExp(r'\.__decrypted\.\d+-\d+$');

/// The key of a temp with the time it was made, 16 digits from 2001 to 2286.
final RegExp _timedVersionOneTemp = RegExp(r'\.__decrypted\.\d{16}-\d+$');

/// The shape of a version 1.0.0 cache entry's key: one escaped flat segment,
/// the marker `.dec.`, the time in microseconds, a dash and the size.
final RegExp _versionOneCacheEntry = RegExp(
  r'^[A-Za-z0-9][A-Za-z0-9._-]*\.dec\.\d+-\d+$',
);

/// The source a version 1.0.0 temp was written with.
const String _versionOneSource = 'decrypt-fresh';

/// The source a version 1.0.0 cache entry was written with.
const String _versionOneCacheSource = 'decrypt-cache';

/// Keys read at once by the leftovers sweep.
const int _tempSweepPage = 500;

/// Whether [key] names a decrypted temp of the version 1.0.0 layout.
bool isDecryptedTempKey(String key) => _versionOneTemp.hasMatch(key);

/// Removes only the decrypted cache entries and temp objects that version
/// 1.0.0 wrote (a temp whose metadata a crash left out included), in [plaintext] and [inner]; answers false when a leftover
/// could not be removed so the next open runs the sweep again.
Future<bool> removeEncryptedFrom1Leftovers({
  required StorageBackend inner,
  StorageBackend? plaintext,
}) async {
  var complete = true;
  if (plaintext != null &&
      !await _removeLeftovers(plaintext, cacheEntries: true)) {
    complete = false;
  }
  if (!await _removeLeftovers(inner, cacheEntries: false)) {
    complete = false;
  }
  return complete;
}

Future<bool> _removeLeftovers(
  StorageBackend store, {
  required bool cacheEntries,
}) async {
  var complete = true;
  String? cursor;
  do {
    final page = await store.listPage(
      '',
      cursor: cursor,
      limit: _tempSweepPage,
    );
    for (final entry in page.entries) {
      final key = entry.key;
      final isCache = cacheEntries && _versionOneCacheEntry.hasMatch(key);
      final isTemp = _versionOneTemp.hasMatch(key);
      if (!isCache && !isTemp) continue;
      final info = await store.head(key);
      if (info == null) continue;
      final source = info.metadata['source'];
      // Version 1.0.0 stored the decrypted bytes first and their metadata after
      // them, so a kill in between left bytes that nothing names. It deleted
      // every key with the marker itself, whatever its metadata.
      final cut =
          _timedVersionOneTemp.hasMatch(key) &&
          info.metadata.isEmpty &&
          info.contentType == null;
      final remove =
          (isCache && source == _versionOneCacheSource) ||
          (isTemp && (source == _versionOneSource || cut));
      if (!remove) continue;
      try {
        await store.delete(key);
      } on StorageError {
        complete = false;
      }
    }
    cursor = page.cursor;
  } while (cursor != null);
  return complete;
}
