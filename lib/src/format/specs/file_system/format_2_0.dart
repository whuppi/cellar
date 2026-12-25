/// The file system's format 2.0: every name the file system backend creates
/// in a bucket folder, and every record and byte layout it writes there.
///
/// A record lists only the fields this build writes. A key the encoder always
/// writes is required; a key it writes only sometimes is optional, and its
/// [FieldSpec] says what the absence means. A key the encoder always writes
/// but may hold null lists `nullValue`, and its doc says what null means.
library;

import 'package:cellar/src/format/spec_types.dart';

// The body identity: the size, time and checksum of one body (sidecar.dart,
// BodyIdentity.toJson).
const _bodyRecord = RecordSpec(
  'body identity',
  carriedLast: true,
  fields: [
    FieldSpec('size', types: {JsonType.integer}),
    FieldSpec('modified', types: {JsonType.integer}, volatile: true),
    FieldSpec(
      'crc32',
      types: {JsonType.string},
      presence: Presence.optional,
      absentMeans: 'nothing walked the bytes, so no checksum was kept',
      pattern: r'^[0-9a-f]{8}$',
    ),
  ],
);

// The fields an entry writes (SidecarEntry._toJson), shared by the current
// entry and the previous one.
const _entryFields = [
  FieldSpec('v', types: {JsonType.integer}),
  FieldSpec('contentType', types: {JsonType.string, JsonType.nullValue}),
  FieldSpec('metadata', types: {JsonType.object}),
  // Null when the entry has no body identity: no body identity was recorded
  // for this entry.
  FieldSpec(
    'body',
    types: {JsonType.object, JsonType.nullValue},
    record: _bodyRecord,
  ),
  FieldSpec(
    'rev',
    types: {JsonType.string},
    presence: Presence.optional,
    absentMeans: 'the entry was written before revisions existed',
    pattern: r'^r[0-9a-f]{32}$',
    volatile: true,
  ),
  FieldSpec(
    'agedFrom',
    types: {JsonType.integer},
    presence: Presence.optional,
    absentMeans: 'the object has no age stamp',
  ),
];

const _previousEntry = RecordSpec(
  'previous entry',
  carriedLast: true,
  fields: _entryFields,
);

// The sidecar `<key>.meta.json`: the current entry at the top level, and the
// replaced entry under `previous`.
const _sidecar = RecordSpec(
  'sidecar',
  carriedLast: true,
  fields: [
    ..._entryFields,
    FieldSpec(
      'previous',
      types: {JsonType.object},
      presence: Presence.optional,
      absentMeans:
          'nothing was replaced: the key was written for the first time',
      record: _previousEntry,
    ),
  ],
  markField: 'v',
);

// The format mark `.cellar/format`.
//
// Read and obeyed by this build, never written by it, and kept as an unknown
// field through every rewrite of the mark:
//   writer  a whole number: the lowest minor of this owner that may change the
//           store. Absent means 0.
//   reader  a whole number: the lowest minor of this owner that may use the
//           store. Absent means 0.
// They are no fields of the spec below, since a build cannot carry a field that
// its spec lists.
const _formatMark = RecordSpec(
  'format mark',
  fields: [
    FieldSpec('v', types: {JsonType.integer}),
    FieldSpec('born', types: {JsonType.integer}),
    FieldSpec('minor', types: {JsonType.integer}),
  ],
);

// The clock file `.cellar/clock`: sixteen bytes, the epoch and the commit
// counter. A sweep an older instance began before a raise of `epoch` may
// finish: it removes only names this spec lets any build remove, and its next
// sweep obeys the mark.
/// The clock file `.cellar/clock`, as the commit counter reads and writes it.
const fileSystemClockLayout2_0 = _clockFile;

const _clockFile = BinaryLayout(
  'clock file',
  length: 16,
  fields: [
    BinaryField('epoch', offset: 0, width: 8),
    BinaryField('commits', offset: 8, width: 8),
  ],
);

// One file or folder name of a key: no capital and no
// character a volume could fold or refuse, never a dot in front, and never a
// name a volume strips or takes for a device. Every other character of a key is
// an escape that starts with `!`.
const _keyName =
    r'(?!\.)(?!(?:con|prn|aux|nul|com[0-9]|lpt[0-9])(?:[./]|$))[a-z0-9_.!-]+';

// The bucket's own records, beside the objects: their names are their keys.
// This build writes `.cellar-state` and `.cellar-state-encrypted`. A later
// version may add a record of this form: this build hides it, never counts,
// evicts, copies or moves it, and removes it only with a prefix delete or a
// clear that covers it. A record's key that has another form, or lies under a
// prefix, is escaped as any key is.
const _recordName = r'\.cellar-[a-z0-9]+(?:-[a-z0-9]+)*';

// The path of a key: folders, then the object's name.
const _keyPath = '(?:(?:$_keyName/)*$_keyName|$_recordName)';

// A body is the path of a key, except the names cellar writes beside a body:
// the sidecar, a write temp and a Windows tombstone. A dot at the end of a name
// is escaped too.
const _bodyName =
    r'^(?!.*\.meta\.json$)(?!.*\.cellar_write\.[0-9a-f]{32}$)'
    r'(?!.*\.cellar_tombstone\.[0-9a-f]{16}$)(?!.*\.(?:/|$))'
    '$_keyPath\$';
const _sidecarName = '^$_keyPath\\.meta\\.json\$';
// A write temp and a tombstone carry no part of the name of their file: only
// the folder, the marker and the owner's hex.
const _writeTempName = '^(?:$_keyName/)*\\.cellar_write\\.[0-9a-f]{32}\$';
const _tombstoneName = '^(?:$_keyName/)*\\.cellar_tombstone\\.[0-9a-f]{16}\$';

/// The file system backend at 2.0.
/// The sidecar record, as the code builds and reads it.
const fileSystemSidecar2_0 = _sidecar;

/// The entry a sidecar keeps under `previous`.
const fileSystemPreviousEntry2_0 = _previousEntry;

/// The body identity a sidecar entry holds.
const fileSystemBody2_0 = _bodyRecord;

/// The format mark `.cellar/format`.
const fileSystemFormatMark2_0 = _formatMark;

/// The file-system store's spec at format 2.0.
const fileSystemFormat2_0 = StoreSpec(
  owner: 'file_system',
  major: 2,
  minor: 0,
  constants: {'stripes': 16},
  names: [
    NameRule('body', pattern: _bodyName, nameClass: NameClass.owned),
    NameRule(
      'sidecar',
      pattern: _sidecarName,
      nameClass: NameClass.owned,
      record: _sidecar,
    ),
    NameRule(
      'writeTemp',
      pattern: _writeTempName,
      nameClass: NameClass.transient,
    ),
    NameRule(
      'tombstone',
      pattern: _tombstoneName,
      nameClass: NameClass.transient,
    ),
    NameRule(
      'reservedTombstone',
      pattern: r'^\.cellar/(?:.*/)?\.cellar_tombstone\.[0-9a-f]{16}$',
      nameClass: NameClass.transient,
    ),
    NameRule(
      'reservedFolder',
      pattern: r'^\.cellar$',
      nameClass: NameClass.reserved,
    ),
    NameRule(
      'ownersFolder',
      pattern: r'^\.cellar/owners$',
      nameClass: NameClass.reserved,
    ),
    NameRule(
      'locksFolder',
      pattern: r'^\.cellar/locks$',
      nameClass: NameClass.reserved,
    ),
    NameRule(
      'handlesFolder',
      pattern: r'^\.cellar/handles$',
      nameClass: NameClass.reserved,
    ),
    NameRule(
      'handleOwnerFolder',
      pattern: r'^\.cellar/handles/[0-9a-f]{16}$',
      nameClass: NameClass.transient,
    ),
    NameRule(
      'handleFolder',
      pattern: r'^\.cellar/handles/[0-9a-f]{16}/[0-9]+$',
      nameClass: NameClass.transient,
    ),
    NameRule(
      'trashFolder',
      pattern: r'^\.cellar/trash$',
      nameClass: NameClass.reserved,
    ),
    NameRule(
      'stagingFolder',
      pattern: r'^\.cellar/staging$',
      nameClass: NameClass.reserved,
    ),
    NameRule(
      'volumesFolder',
      pattern: r'^\.cellar/volumes$',
      nameClass: NameClass.reserved,
    ),
    NameRule(
      'volumeKeyFolder',
      pattern: '^\\.cellar/volumes(?:/$_keyName)+\$',
      nameClass: NameClass.reserved,
    ),
    NameRule(
      'formatMark',
      pattern: r'^\.cellar/format$',
      nameClass: NameClass.owned,
      record: _formatMark,
    ),
    NameRule(
      'formatTemp',
      pattern: r'^\.cellar/format\.[0-9a-f]{32}\.tmp$',
      nameClass: NameClass.transient,
    ),
    NameRule(
      'clock',
      pattern: r'^\.cellar/clock$',
      nameClass: NameClass.owned,
      layout: _clockFile,
    ),
    NameRule(
      'stripeLock',
      pattern: r'^\.cellar/locks/[0-9a-f]$',
      nameClass: NameClass.reserved,
    ),
    NameRule(
      'volumeLock',
      pattern: r'^\.cellar/locks/10$',
      nameClass: NameClass.reserved,
    ),
    NameRule(
      'changeKeyLock',
      pattern: r'^\.cellar/locks/c[0-9a-f]$',
      nameClass: NameClass.reserved,
    ),
    NameRule(
      'pinKeyLock',
      pattern: r'^\.cellar/locks/p[0-9a-f]$',
      nameClass: NameClass.reserved,
    ),

    NameRule(
      'owner',
      pattern: r'^\.cellar/owners/[0-9a-f]{16}$',
      nameClass: NameClass.transient,
    ),
    NameRule(
      'handle',
      pattern: r'^\.cellar/handles/[0-9a-f]{16}/[0-9]+/[^/]+$',
      nameClass: NameClass.transient,
    ),
    // A volume of a key is a folder named `.v` and sixteen lower-case hex
    // digits, under `volumes/<the key's folders>/`, that holds a regular file
    // named `made`. The engine's folder is `data` inside it. Presence of `made`
    // is the whole test: its content is not read. 2.0.0 writes the two bytes
    // `1` and a line feed. A later build may write more bytes after the first
    // line, and may add files and folders beside `made` and `data` whose names
    // begin with a dot; a build that does not know them leaves them and carries
    // them through a copy and a move. A folder of that name without `made` is
    // not a volume and may be removed.
    NameRule(
      'volume',
      pattern: '^\\.cellar/volumes(?:/$_keyName)+/\\.v[0-9a-f]{16}(?:/.*)?\$',
      nameClass: NameClass.volumeInterior,
    ),
    NameRule(
      'trash',
      pattern: r'^\.cellar/trash/[0-9a-f]{16}(?:/.*)?$',
      nameClass: NameClass.transient,
    ),
    NameRule(
      'staging',
      pattern: r'^\.cellar/staging/[0-9a-f]{32}(?:/.*)?$',
      nameClass: NameClass.transient,
    ),
  ],
);
