/// Stores that cellar 1.0.0 wrote with keys that meet cellar's own names, as the
/// files it left: 1.0.0 checked neither a `keyPrefix` nor the keys of a
/// `FileSystemBackend` used directly, so both could write below `.cellar/`.
///
/// `tool/downgrade_driver.dart` runs the published 1.0.0
/// (`test/downgrade_100/bin/reserved_names.dart`) and holds these files to what
/// it writes, byte for byte.
library;

/// A folder name that 2.0.0 gives a volume.
const String reservedWrapper = '.v0123456789abcdef';

/// The metadata file 1.0.0 wrote beside each of these objects.
const String _sidecar = '{"contentType":"t/x","metadata":{}}';

/// The files of one object whose bytes are its path.
Map<String, String> _object(String path) => {
  path: path,
  '$path.meta.json': _sidecar,
};

/// The files of each store by the store's name, by path below the bucket.
final Map<String, Map<String, String>> reservedStores1_0 = {
  // Written through `Cellar`: valid keys that only resemble cellar's names.
  'resembling': {
    ..._object('volumes/a'),
    ..._object('k/made'),
    ..._object('k/data/f'),
    ..._object('trash/x'),
    ..._object('staging/x'),
  },
  // Written with `keyPrefix: 'k/.v<16 hex>'`.
  'dotSegment': _object('k/$reservedWrapper/f'),
  // Written with `keyPrefix: '.cellar/volumes/k/.v<16 hex>'`.
  'insideVolumes': _object('.cellar/volumes/k/$reservedWrapper/f'),
  // Written with `keyPrefix: '.cellar/volumes/k/.v<16 hex>/data'`.
  'likeAnEngine': _object('.cellar/volumes/k/$reservedWrapper/data/f'),
  // Written through a `FileSystemBackend` used directly.
  'elsewhere': {
    ..._object('.cellar/mine'),
    ..._object('.cellar/volumes/f'),
    ..._object('.cellar/staging/f/g'),
  },
};
