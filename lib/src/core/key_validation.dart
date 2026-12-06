import 'package:cellar/src/core/errors.dart';

/// Valid characters for a single key segment.
///
/// Must start with alphanumeric. May contain alphanumeric, hyphen,
/// underscore, or dot. This matches the safe intersection across:
/// - Local filesystem (macOS APFS, Windows NTFS, Linux ext4)
/// - IndexedDB (web)
/// - S3-compatible object storage
///
/// `/` is NOT part of a segment — it's the separator between segments.
final _validSegment = RegExp(r'^[a-zA-Z0-9][a-zA-Z0-9._-]*$');

/// Validate a storage key.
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
/// 'a:b'               ← colon (Windows-unsafe)
/// ```
///
/// Throws [InvalidKeyError] with a clear message on invalid keys.
void validateKey(String key) {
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

/// Ends the name of the file that keeps an object's content type and metadata
/// on the filesystem, beside the object. Frozen: stored names carry it.
const String sidecarSuffix = '.meta.json';

/// Marks the name of a file a write fills before it is renamed over its
/// destination. Frozen: stored names carry it.
const String writeTempSuffix = '.cellar_write.';

/// Marks the name of a file a Windows delete renames the object to. Frozen:
/// stored names carry it.
const String tombstoneSuffix = '.cellar_tombstone.';

/// The folder at the root of a filesystem bucket that holds cellar's own
/// files (its lock files and its clock). Frozen: stored names carry it. No
/// key can lie in it, since a segment starts with a letter or a digit.
const String reservedFolderName = '.cellar';

/// The key of the record a bucket's runner keeps beside its objects. No caller
/// can name it (a key segment must start with a letter or a digit), and the
/// scope leaves it out of its listings, sizes and reports, so it is never seen
/// as an object. Only the empty prefix reaches it: a `deletePrefix` of `''`
/// removes it with everything else.
const String stateKey = '.cellar-state';

/// Whether the backend key [backendKey] is the bucket's record, under any
/// prefix.
bool isStateKey(String backendKey) =>
    backendKey == stateKey || backendKey.endsWith('/$stateKey');

/// Validate [key] as the key of an object about to be created or replaced.
///
/// Everything [validateKey] checks, and one more rule: no segment may end in
/// [sidecarSuffix] or contain [writeTempSuffix] or [tombstoneSuffix]. The
/// filesystem keeps its own files under those names, so an object stored
/// under one would be overwritten by cellar's file, or hidden from listings.
/// Every platform refuses them, so the same call gives the same result
/// everywhere. Reading, `head`, `exists`, deleting and listing use
/// [validateKey]: an object an earlier version stored under such a key stays
/// reachable.
///
/// Throws [InvalidKeyError] naming the shape and the segment.
void validateKeyForWrite(String key) {
  validateKey(key);
  for (final segment in key.split('/')) {
    final shape = segment.endsWith(sidecarSuffix)
        ? 'ends in "$sidecarSuffix", the end of the name of the file that '
              'holds an object\'s content type and metadata on the filesystem'
        : segment.contains(writeTempSuffix)
        ? 'contains "$writeTempSuffix", which marks the name of a file '
              'cellar fills while it writes an object on the filesystem'
        : segment.contains(tombstoneSuffix)
        ? 'contains "$tombstoneSuffix", which marks the name of a file '
              'cellar leaves behind while it deletes an object on Windows'
        : null;
    if (shape != null) {
      throw InvalidKeyError(
        key,
        'Segment "$segment" $shape; rename the segment',
      );
    }
  }
}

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
