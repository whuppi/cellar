/// The part store's format 1.0: the records and parts the engine writes into a
/// caller's store, and the format mark, at format major 1, minor 0.
///
/// The engine maps two spaces onto the caller's store: a record space, whose
/// keys are the caller's keys, and a part space, whose keys name a generation
/// and an index. A record key is any key the caller gives, except the mark and
/// a key of the part space's exact shape; the part space is named by its own
/// rule below.
///
/// A record lists only the fields this build writes. A key the encoder always
/// writes is required; a key it writes only sometimes is optional, and its
/// [FieldSpec] says what the absence means.
library;

import 'package:cellar/src/format/spec_types.dart';

/// The object record, as the engine builds and reads it.
const partStoreObjectRecord1_0 = _objectRecord;

/// The format mark `.cellar/format`, as the engine builds and reads it.
const partStoreFormatMark1_0 = _formatMark;

// One object record.
const _objectRecord = RecordSpec(
  'object record',
  fields: [
    FieldSpec('v', types: {JsonType.integer}),
    FieldSpec(
      'rev',
      types: {JsonType.string},
      pattern: r'^r[0-9a-f]{24}$',
      volatile: true,
    ),
    FieldSpec(
      'generation',
      types: {JsonType.string},
      pattern: r'^[0-9a-f]{32}$',
      volatile: true,
    ),
    FieldSpec('partCount', types: {JsonType.integer}),
    FieldSpec('partSize', types: {JsonType.integer}),
    FieldSpec('size', types: {JsonType.integer}),
    // Null when the caller gave no content type.
    FieldSpec('contentType', types: {JsonType.string, JsonType.nullValue}),
    FieldSpec('metadata', types: {JsonType.object}),
    FieldSpec('writtenAt', types: {JsonType.integer}, volatile: true),
    FieldSpec(
      'agedFrom',
      types: {JsonType.integer},
      presence: Presence.optional,
      absentMeans: 'the object has no age stamp',
    ),
    FieldSpec(
      'crc32',
      types: {JsonType.string},
      presence: Presence.optional,
      absentMeans: 'the store keeps no checksum',
      pattern: r'^[0-9a-f]{8}$',
    ),
    FieldSpec(
      'shared',
      types: {JsonType.boolean},
      presence: Presence.optional,
      absentMeans: 'the record alone names its generation',
    ),
  ],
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

const _partSpaceName = r'^part-space/[0-9a-f]{32}/[0-9]+$';

/// The part store engine at 1.0.
const partStoreFormat1_0 = StoreSpec(
  owner: 'part_store',
  major: 1,
  minor: 0,
  names: [
    NameRule(
      'formatMark',
      pattern: r'^\.cellar/format$',
      nameClass: NameClass.owned,
      record: _formatMark,
    ),
    NameRule(
      'record',
      pattern: r'^(?!\.cellar/)(?!part-space/[0-9a-f]{32}/).+$',
      nameClass: NameClass.owned,
      record: _objectRecord,
    ),
    NameRule('part', pattern: _partSpaceName, nameClass: NameClass.owned),
    NameRule(
      'kept',
      pattern: r'^\.cellar/kept/[0-9a-f]{32}$',
      nameClass: NameClass.reserved,
    ),
  ],
);
