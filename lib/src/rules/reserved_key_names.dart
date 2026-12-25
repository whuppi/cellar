/// The frozen file-system names cellar keeps beside objects, and the refusal
/// that every operation makes that would create a key with one of them.
library;

import 'package:cellar/src/contract/errors.dart' show InvalidKeyError;

/// Ends the name of the file that keeps an object's content type and metadata
/// on the filesystem, beside the object. Frozen: stored names carry it.
const String sidecarSuffix = '.meta.json';

/// Marks the name of a file a write fills before it is renamed over its
/// destination. Frozen: stored names carry it.
const String writeTempSuffix = '.cellar_write.';

/// Marks the name of a file a delete-while-open renames the object to. Frozen:
/// stored names carry it.
const String tombstoneSuffix = '.cellar_tombstone.';

final RegExp _tempName = RegExp(
  '${RegExp.escape(writeTempSuffix)}'
  r'(?:[0-9a-f]{13}|[0-9a-f]{16}|[0-9a-f]{32})$'
  '|^${RegExp.escape(tombstoneSuffix)}'
  r'[0-9a-f]{16}$'
  '|.${RegExp.escape(tombstoneSuffix)}'
  r'[0-9a-f]{13}$',
);

/// Whether [name] is one a build of cellar gives to a write temp or to a
/// tombstone: the marker and a stamp of 16 or 32 hex digits, or, after the name
/// of the object's file, of 13 (a clock in microseconds, which an earlier build
/// used). A name with the marker and any other ending is an object's that an
/// earlier build stored.
bool isTempName(String name) => _tempName.hasMatch(name);

/// The refusal of one key [segment] that names a file-system file cellar owns,
/// or null when it does not.
String? fileSystemOwnedSegmentRefusal(String segment) {
  final shape = segment.endsWith(sidecarSuffix)
      ? 'ends in "$sidecarSuffix", the end of the name of the file that '
            'holds an object\'s content type and metadata on the filesystem'
      : segment.contains(writeTempSuffix)
      ? 'contains "$writeTempSuffix", which marks the name of a file '
            'cellar fills while it writes an object on the filesystem'
      : segment.contains(tombstoneSuffix)
      ? 'contains "$tombstoneSuffix", which marks the name of a file '
            'cellar leaves behind while it deletes an object on a system '
            'that cannot delete an open file'
      : null;
  return shape;
}

/// Throws [InvalidKeyError] when [segment] of [key] names a file-system file
/// cellar owns.
void refuseFileSystemOwnedSegment(String key, String segment) {
  final shape = fileSystemOwnedSegmentRefusal(segment);
  if (shape != null) {
    throw InvalidKeyError(key, 'Segment "$segment" $shape; rename the segment');
  }
}
