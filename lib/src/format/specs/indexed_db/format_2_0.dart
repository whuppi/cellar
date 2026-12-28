/// IndexedDB's format 2.0: every object store row, database and OPFS folder
/// name a web bucket creates, and every record it writes, at schema version 2
/// (which opens database version 2000) and format major 2, minor 0.
///
/// A record lists only the fields this build writes. A key the encoder always
/// writes is required; a key it writes only sometimes is optional, and its
/// [FieldSpec] says what the absence means. A key the encoder always writes
/// but may hold null lists `nullValue`, and its doc says what null means.
///
/// The names cover what the bucket creates: the rows of its three object
/// stores, its database and each volume database it names, and the OPFS
/// folders of directory volumes and of materialized handles. A volume's
/// contents are the volume's own, and a volume's own names are the registry's;
/// both appear here as `volumeInterior` below their root.
library;

import 'package:cellar/src/format/spec_types.dart';

// One `objects` row.
//
// Read by this build, never written by it, and kept as an unknown field when the
// row is changed in place:
//   partSize  a whole number of 1 or more: the size of every part of this body
//             but the last. Absent means the constant `partSize` below.
const _objectsRow = RecordSpec(
  'objects row',
  fields: [
    FieldSpec('size', types: {JsonType.integer}),
    FieldSpec(
      'rev',
      types: {JsonType.string},
      presence: Presence.optional,
      absentMeans: 'no revision: the etag is t followed by writtenAt',
      pattern: r'^r[0-9a-f]{32}$',
      volatile: true,
    ),
    FieldSpec('contentType', types: {JsonType.string, JsonType.nullValue}),
    FieldSpec('metadata', types: {JsonType.object}),
    FieldSpec('writtenAt', types: {JsonType.integer}, volatile: true),
    // Null when the object has no age stamp.
    FieldSpec('agedFrom', types: {JsonType.integer, JsonType.nullValue}),
    FieldSpec(
      'generation',
      types: {JsonType.string},
      pattern: r'^[0-9a-f]{16}$',
      volatile: true,
    ),
    FieldSpec(
      'lease',
      types: {JsonType.string},
      pattern: r'^[0-9a-f]{16}$',
      volatile: true,
    ),
    FieldSpec('partCount', types: {JsonType.integer}),
    // Null when nothing walked the bytes and no checksum was kept.
    FieldSpec(
      'crc32',
      types: {JsonType.string, JsonType.nullValue},
      pattern: r'^[0-9a-f]{8}$',
    ),
  ],
);

// The format mark row `reserved/format`.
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
  'format mark row',
  fields: [
    FieldSpec('v', types: {JsonType.integer}),
    FieldSpec('born', types: {JsonType.integer}),
    FieldSpec('minor', types: {JsonType.integer}),
  ],
);

// A volume row `reserved/volumes/<key>`.
const _volumeRow = RecordSpec(
  'volume row',
  fields: [
    FieldSpec('name', types: {JsonType.string}),
    FieldSpec(
      'form',
      types: {JsonType.string},
      presence: Presence.optional,
      absentMeans: 'an indexed-database volume: the form is written only for a directory volume',
      pattern: r'^opfs$',
    ),
  ],
);

// A tombstone row `reserved/volumes/.tombstone/<name>` (_tombstoneRecord).
const _tombstoneRow = RecordSpec(
  'tombstone row',
  fields: [
    FieldSpec('name', types: {JsonType.string}),
    FieldSpec('kind', types: {JsonType.string}, pattern: r'^(copy|delete)$'),
    FieldSpec('putAt', types: {JsonType.integer}, volatile: true),
    FieldSpec(
      'form',
      types: {JsonType.string},
      presence: Presence.optional,
      absentMeans: 'an indexed-database volume: the form is written only for a directory volume',
      pattern: r'^opfs$',
    ),
  ],
);

/// The `objects` row, as the store builds and reads it.
const indexedDbObjectsRow2_0 = _objectsRow;

/// The format mark row `reserved/format`.
const indexedDbFormatMark2_0 = _formatMark;

/// A volume row `reserved/volumes/<key>`.
const indexedDbVolumeRow2_0 = _volumeRow;

/// A tombstone row `reserved/volumes/.tombstone/<name>`.
const indexedDbTombstoneRow2_0 = _tombstoneRow;

/// The Web Lock names of the browser store and the modes each is taken in.
/// A database name or key inside a name is `Uri.encodeComponent` of it: that
/// leaves `!` and the characters `'()*~` as they are and encodes a space as
/// `%20`, which the browser's own `encodeURIComponent` does not.
const indexedDbLocks2_0 = [
  (
    name: 'handle',
    pattern: r"^cellar h (?:[A-Za-z0-9\-_.!~*'()]|%[0-9A-F]{2})+ \S+$",
    modes: ['exclusive'],
  ),
  (
    name: 'generation',
    pattern: r"^cellar-gen:(?:[A-Za-z0-9\-_.!~*'()]|%[0-9A-F]{2})+:\S+$",
    modes: ['exclusive', 'shared'],
  ),
  (
    name: 'copy',
    pattern:
        r"^cellar c (?:[A-Za-z0-9\-_.!~*'()]|%[0-9A-F]{2})+ "
        r"(?:[A-Za-z0-9\-_.!~*'()]|%[0-9A-F]{2})+$",
    modes: ['exclusive'],
  ),
  (
    name: 'held',
    pattern: r"^cellar held (?:[A-Za-z0-9\-_.!~*'()]|%[0-9A-F]{2})+$",
    modes: ['exclusive', 'shared'],
  ),
  (
    name: 'key',
    pattern:
        r"^cellar k (?:[A-Za-z0-9\-_.!~*'()]|%[0-9A-F]{2})+ [a-z]+ "
        r"(?:[A-Za-z0-9\-_.!~*'()]|%[0-9A-F]{2})+$",
    modes: ['exclusive', 'shared'],
  ),
];

const _bucketDatabaseName = r'^databases/(?!.*__volume__[0-9a-f]{16}$)[^/]+$';
const _volumeDatabaseName = r'^databases/[^/]+__volume__[0-9a-f]{16}$';
const _opfsVolumeName = r'^opfs/cellar-volumes/d-[^/]+/v[0-9a-f]{16}$';

/// The IndexedDB backend at 2.0.
const indexedDbFormat2_0 = StoreSpec(
  owner: 'indexed_db',
  major: 2,
  minor: 0,
  databaseVersion: 2,
  constants: {'partSize': 4194304, 'inlinePartCeiling': 1048576},
  names: [
    NameRule(
      'objectsStore',
      pattern: r'^objects$',
      nameClass: NameClass.reserved,
    ),
    NameRule('partsStore', pattern: r'^parts$', nameClass: NameClass.reserved),
    NameRule(
      'reservedStore',
      pattern: r'^reserved$',
      nameClass: NameClass.reserved,
    ),
    NameRule(
      'objects',
      pattern: r'^objects/.+$',
      nameClass: NameClass.owned,
      record: _objectsRow,
    ),
    // A body is cut into parts of exactly `partSize` bytes; the last one holds
    // the rest, and an empty body has no part. The value of a part is a Blob, or
    // for a last part of at most `inlinePartCeiling` bytes a Uint8Array of its
    // bytes, and nothing else. A writer stores a full part as a Blob where the
    // browser stores Blobs, else as bytes; a reader takes either at any size.
    // Which of the two a small last part is, is the writer's choice, and a build
    // may choose otherwise with no new minor.
    NameRule(
      'part',
      pattern: r'^parts/.+/[0-9a-f]{16}/[0-9]+$',
      nameClass: NameClass.owned,
    ),
    NameRule(
      'commits',
      pattern: r'^reserved/commits$',
      nameClass: NameClass.owned,
    ),
    NameRule(
      'formatMark',
      pattern: r'^reserved/format$',
      nameClass: NameClass.owned,
      record: _formatMark,
    ),
    NameRule(
      'volume',
      pattern: r'^reserved/volumes/(?!\.tombstone/).+$',
      nameClass: NameClass.owned,
      record: _volumeRow,
    ),
    NameRule(
      'tombstone',
      pattern: r'^reserved/volumes/\.tombstone/.+$',
      nameClass: NameClass.owned,
      record: _tombstoneRow,
    ),
    // A kept generation: the parts of the generation named by the row are never
    // swept. This build never writes the row.
    NameRule(
      'kept',
      pattern: r'^reserved/kept/[0-9a-f]{16}$',
      nameClass: NameClass.reserved,
    ),
    NameRule(
      'bucketDatabase',
      pattern: _bucketDatabaseName,
      nameClass: NameClass.owned,
    ),
    NameRule(
      'volumeDatabase',
      pattern: _volumeDatabaseName,
      nameClass: NameClass.owned,
    ),
    // A store inside a volume: the engine's whole database, which a copy
    // reproduces store by store. The database itself is `volumeDatabase`.
    NameRule(
      'volumeInterior',
      pattern: r'^databases/[^/]+__volume__[0-9a-f]{16}/.+$',
      nameClass: NameClass.volumeInterior,
    ),
    NameRule(
      'opfsVolume',
      pattern: _opfsVolumeName,
      nameClass: NameClass.owned,
    ),
    NameRule(
      'opfsVolumeInterior',
      pattern: r'^opfs/cellar-volumes/d-[^/]+/v[0-9a-f]{16}/.+$',
      nameClass: NameClass.volumeInterior,
    ),
    NameRule(
      'opfsHandle',
      pattern: r'^opfs/cellar-handles/d-[^/]+/[0-9a-f]{16}/[0-9]+$',
      nameClass: NameClass.transient,
    ),
  ],
  // The 1.0.0 layout, read and drained by the 1.0.0 reader: its `files` store
  // rows, manifests and chunk rows. This build writes no object there. Its one
  // write is the removal record, over the manifest of an object that a change
  // replaced or deleted: the manifest's row shape with an empty body, no content
  // type, the old `writtenAt`, and exactly four metadata names: the old
  // `generation` and `chunkCount` (at least 1), `totalSize` `0`, and
  // `cellar.removed` `1`. It says that no object stands at the key and that the
  // rows it names are still chunks. Those rows and then the record are deleted
  // under the generation's exclusive lock, once no reader holds it.
  carries: [
    NameRule('filesStore', pattern: r'^files$', nameClass: NameClass.transient),
    NameRule(
      'filesRow',
      pattern: r'^files/(?!.+__manifest$)(?!.+__g[0-9]+__c[0-9]+$).+$',
      nameClass: NameClass.transient,
    ),
    NameRule(
      'filesManifest',
      pattern: r'^files/.+__manifest$',
      nameClass: NameClass.transient,
    ),
    NameRule(
      'filesChunk',
      pattern: r'^files/.+__g[0-9]+__c[0-9]+$',
      nameClass: NameClass.transient,
    ),
  ],
);
