import 'package:cellar/src/contract/errors.dart';

import 'reserved_key_names.dart';

export 'reserved_key_names.dart'
    show sidecarSuffix, writeTempSuffix, tombstoneSuffix;

/// The most characters a key may have, counted as Dart counts a string's
/// length, of the key a backend is given (a scope's prefix included). It is the
/// same on every platform, so a store that works on one works on the others.
/// Only a call that would create a longer key is refused: see
/// `KeyTooLongError`.
const int maxKeyLength = 320;

/// Valid characters for a single key segment.
///
/// Must start with alphanumeric. May contain alphanumeric, hyphen,
/// underscore, or dot. This matches the safe intersection across every
/// store cellar supports: a local filesystem, a database, and object
/// storage.
///
/// `/` is NOT part of a segment — it's the separator between segments.
final _validSegment = RegExp(r'^[a-zA-Z0-9][a-zA-Z0-9._-]*$');

/// Validate a storage key.
///
/// The length limit, [maxKeyLength], is not checked here: a read of a key that
/// an older build stored longer must still work. A call that creates a key
/// checks the length in `StorageScope.checkCreatable`.
///
/// Keys are relative paths with `/` as the separator. Each segment
/// between slashes must match `[a-zA-Z0-9][a-zA-Z0-9._-]*`.
///
/// ## Valid examples
/// ```
/// 'photos/sunset'
/// 'user/u1/avatar'
/// 'models/abc123/content'
/// 'a'
/// ```
///
/// ## Invalid examples
/// ```
/// ''                  ← empty
/// '/photos'           ← leading slash
/// 'photos/'           ← trailing slash
/// 'photos//sunset'    ← consecutive slashes
/// '../secrets'        ← path traversal
/// 'my file.txt'       ← space in segment
/// 'a:b'               ← colon (unsafe on some filesystems)
/// ```
///
/// Throws [InvalidKeyError] with a clear message on invalid keys.
///
/// Every operation that takes a key calls this: a write, a read, a head, an
/// existence check, a delete, a copy or a move on either side, a metadata
/// change, a materialize, and a volume. A key with a segment that ends in
/// [sidecarSuffix] or contains [writeTempSuffix] or [tombstoneSuffix] is
/// refused by all of them, the same way on every platform, because the
/// filesystem keeps its own files under those names: a key with such a segment
/// is not a key at all. Those names are stored only by earlier builds; an
/// object stored under one is unreachable from this build.
void validateKey(String key) {
  _validateKeyShape(key);
  for (final segment in key.split('/')) {
    refuseFileSystemOwnedSegment(key, segment);
  }
}

/// The check a backend makes of each key it is given: the reserved-segment rule
/// of [validateKey], without its grammar, since a backend stores the names it
/// is given. A key starting with `.` is one of the bucket's own records, the
/// state records and the chunk layer's names beside them; no caller can name
/// one, and the scope and the layers above the backend read and write them.
void validateBackendKey(String key) {
  if (key.startsWith('.')) return;
  for (final segment in key.split('/')) {
    refuseFileSystemOwnedSegment(key, segment);
  }
}

/// The check a backend makes of each prefix it is given: the reserved-segment
/// rule of [validateBackendKey] over the prefix's segments, where a trailing
/// `/` is allowed, and the empty prefix and a prefix of the bucket's own
/// records (starting with `.`) pass.
void validateBackendPrefix(String prefix) {
  if (prefix.startsWith('.')) return;
  for (final segment in prefix.split('/')) {
    refuseFileSystemOwnedSegment(prefix, segment);
  }
}

void _validateKeyShape(String key) {
  if (key.isEmpty) {
    throw InvalidKeyError(key, 'Key cannot be empty');
  }
  if (key.startsWith('/')) {
    throw InvalidKeyError(key, 'Key cannot start with /');
  }
  if (key.endsWith('/')) {
    throw InvalidKeyError(key, 'Key cannot end with /');
  }
  if (key.contains('//')) {
    throw InvalidKeyError(key, 'Key cannot contain consecutive slashes');
  }
  if (key.contains('\x00')) {
    throw InvalidKeyError(key, 'Key cannot contain null bytes');
  }

  final segments = key.split('/');
  for (final segment in segments) {
    if (segment == '.' || segment == '..') {
      throw InvalidKeyError(key, 'Path traversal not allowed: $segment');
    }
    if (segment.isEmpty) {
      throw InvalidKeyError(key, 'Key contains empty segment');
    }
    if (!_validSegment.hasMatch(segment)) {
      throw InvalidKeyError(key, 'Invalid characters in segment: $segment');
    }
  }
}

/// The folder at the root of a filesystem bucket that holds cellar's own
/// files (its format mark, lock files, commit counter, handles and volumes).
/// Frozen: stored names carry it. No
/// key can lie in it, since a segment starts with a letter or a digit.
const String reservedFolderName = '.cellar';

/// The key of the record a bucket's runner keeps beside its objects. No caller
/// can name it (a key segment must start with a letter or a digit), and the
/// scope leaves it out of its listings, sizes and reports, so it is never seen
/// as an object. Only the empty prefix reaches it: a `deletePrefix` of `''`
/// deletes it with everything else.
const String stateKey = '.cellar-state';

/// The key of the record the encryption layer keeps beside the bucket's
/// objects: its format mark, with the version of its layout and the format the
/// store was created at. Hidden from callers as [stateKey] is.
const String encryptedStateKey = '.cellar-state-encrypted';

/// Whether [name] is a record of a backend's reserved space: under the
/// [reservedFolderName] prefix. No caller key can begin with a dot, so every
/// enumerating operation skips such a name whole and never decodes it.
bool isReservedRecordName(String name) =>
    name.startsWith('$reservedFolderName/');

/// What the last segment of every record cellar keeps beside a bucket's objects
/// begins with: [stateKey], [encryptedStateKey], and any record a later version
/// adds. Frozen: a build hides by it the records it does not know.
const String ownRecordPrefix = '.cellar-';

/// Whether the backend key [backendKey] is one of the bucket's own records,
/// under any prefix: its last segment begins with [ownRecordPrefix]. The runner
/// writes [stateKey] and the encryption layer [encryptedStateKey]; any other
/// such name is a later version's record, treated as those two are.
///
/// Only the last segment is asked. It always comes from a key the grammar
/// checked, so no `keyPrefix`, whatever it holds, can make an application's
/// object look like a record.
bool isStateKey(String backendKey) =>
    backendKey.startsWith(ownRecordPrefix, backendKey.lastIndexOf('/') + 1);

/// The proper ancestors of the valid [key], nearest first: `a/b/c` has
/// `a/b` and `a`. A key with one segment has none.
List<String> keyAncestors(String key) {
  final ancestors = <String>[];
  var cut = key.lastIndexOf('/');
  while (cut > 0) {
    ancestors.add(key.substring(0, cut));
    cut = key.lastIndexOf('/', cut - 1);
  }
  return ancestors;
}

/// Validate a prefix used for listing/deleting.
///
/// Same rules as [validateKey] but allows trailing `/` (required for
/// prefix operations) and allows empty string (list everything).
void validatePrefix(String prefix) {
  if (prefix.isEmpty) return;

  // Strip trailing slash for validation, then validate as key
  final normalized = prefix.endsWith('/')
      ? prefix.substring(0, prefix.length - 1)
      : prefix;
  if (normalized.isEmpty) return;

  validateKey(normalized);
}
