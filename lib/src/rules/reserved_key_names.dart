/// The frozen file-system names cellar keeps beside objects, and the refusal
/// that every key-taking operation makes of a key with one of them.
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
