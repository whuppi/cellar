/// The file-system store at 1.0.0, transcribed from the 1.0.0 tree
/// (`scratch/t-1185/inventory-1.md`, file_system). Format 1 has no mark and no
/// reserved folder: a store is plain files, a body at its key and a sidecar
/// beside it. Its literal names and values are frozen: this file imports the
/// vocabulary only.
library;

import 'package:cellar/src/format/spec_types.dart';

/// The 1.0.0 sidecar `<key>.meta.json`: its two fields and nothing else. 1.0.0
/// dropped any other field on an update, so no field is carried.
const fileSystemSidecar1_0 = RecordSpec(
  'sidecar',
  fields: [
    FieldSpec('contentType', types: {JsonType.string, JsonType.nullValue}),
    FieldSpec('metadata', types: {JsonType.object}),
  ],
);

/// The file-system store at 1.0.0.
const fileSystemFormat1_0 = StoreSpec(
  owner: 'file_system',
  major: 1,
  minor: 0,
  names: [
    // A buffered write writes the body in place, with no temp, so a crash
    // mid-write leaves a torn body. No name rule covers a torn body: it is the
    // same name as a whole one.
    NameRule(
      'body',
      pattern:
          r'^(?!.*\.meta\.json$)(?!.*\.cellar_write\.[0-9a-f]+$)'
          r'(?!.*\.cellar_tombstone\.[0-9a-f]+$).+$',
      nameClass: NameClass.owned,
    ),
    NameRule(
      'sidecar',
      pattern: r'^.+\.meta\.json$',
      nameClass: NameClass.owned,
      record: fileSystemSidecar1_0,
    ),
    // A streamed write's temp. Not pinned at v1.0.0: the width of the stamp.
    NameRule(
      'writeTemp',
      pattern: r'^.+\.cellar_write\.[0-9a-f]+$',
      nameClass: NameClass.transient,
    ),
    // Windows only: a file renamed aside before its delete. Not pinned at
    // v1.0.0: whether 1.0.0 swept these at open, and the width of the stamp.
    NameRule(
      'tombstone',
      pattern: r'^.+\.cellar_tombstone\.[0-9a-f]+$',
      nameClass: NameClass.transient,
    ),
  ],
);
