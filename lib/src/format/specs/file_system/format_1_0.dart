/// The file-system store at 1.0.0, transcribed from the code of
/// tag v1.0.0. Format 1 has no mark and no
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
          r'^(?!.*\.meta\.json$)(?!.*\.cellar_write\.[0-9a-f]{13}$)'
          r'(?!.*\.cellar_tombstone\.[0-9a-f]{13}$).+$',
      nameClass: NameClass.owned,
    ),
    NameRule(
      'sidecar',
      pattern: r'^.+\.meta\.json$',
      nameClass: NameClass.owned,
      record: fileSystemSidecar1_0,
    ),
    // A streamed write's temp. The stamp is the clock in microseconds, in hex:
    // 13 digits from 1978 to 2112. A name with the marker and another ending is
    // a caller's object, since 1.0.0 refused no key.
    NameRule(
      'writeTemp',
      pattern: r'^.+\.cellar_write\.[0-9a-f]{13}$',
      nameClass: NameClass.transient,
    ),
    // Windows only: a file renamed aside before its delete, with the same
    // stamp. 1.0.0 swept every name with the marker at its opening, on Windows
    // alone.
    NameRule(
      'tombstone',
      pattern: r'^.+\.cellar_tombstone\.[0-9a-f]{13}$',
      nameClass: NameClass.transient,
    ),
  ],
);
