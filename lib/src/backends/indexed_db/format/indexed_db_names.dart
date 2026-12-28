/// The current IndexedDB store names and key shapes, spelled once.
library;

/// The store holding one record per object.
const String indexedDbObjectsStore = 'objects';

/// The store holding object bodies in parts.
const String indexedDbPartsStore = 'parts';

/// The store holding every cellar row that is not an object or a part.
const String indexedDbReservedStore = 'reserved';

/// The reserved-store key prefix of a volume row.
const String indexedDbVolumesKind = 'volumes/';

/// The reserved-store key of the commit counter.
const String indexedDbCommitsKey = 'commits';

/// The reserved-store key of the format mark.
const String indexedDbFormatKey = 'format';

/// The prefix of a volume tombstone's key inside the volumes kind.
const String indexedDbTombstonePrefix = '.tombstone/';

/// The reserved-store key prefix of a generation that a row keeps: the parts of
/// a generation whose row `kept/<generation>` exists are never swept.
const String indexedDbKeptPrefix = 'kept/';
