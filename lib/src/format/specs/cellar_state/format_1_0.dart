/// The bucket's saved runner state, `.cellar-state`, at version 1.0: the one
/// record the lifecycle runner writes through the backend. It has no row in
/// `tool/formats.yaml`; its owner is named here so its shape has a spec.
///
/// The encoder (bucket_state.dart, toBytes) writes every key every time, so
/// every key is required. A key that may hold null says what null means in its
/// doc.
library;

import 'package:cellar/src/format/spec_types.dart';

/// The bucket state record, as the runner builds it.
const cellarStateRecord1_0 = _stateRecord;

// The record's fields (BucketState.toBytes). `v` is the record's version and
// is always 1 at this spec.
const _stateRecord = RecordSpec(
  'bucket state',
  fields: [
    FieldSpec('v', types: {JsonType.integer}),
    FieldSpec('bits', types: {JsonType.integer}),
    FieldSpec(
      'current',
      types: {JsonType.string},
      pattern: r'^[A-Za-z0-9+/]*={0,2}$',
      volatile: true,
    ),
    FieldSpec(
      'previous',
      types: {JsonType.string},
      pattern: r'^[A-Za-z0-9+/]*={0,2}$',
      volatile: true,
    ),
    FieldSpec('turnBytes', types: {JsonType.integer}, volatile: true),
    // Null when the bucket has not counted yet.
    FieldSpec(
      'estimate',
      types: {JsonType.integer, JsonType.nullValue},
      volatile: true,
    ),
    // Null when the bucket has not counted yet.
    FieldSpec(
      'objects',
      types: {JsonType.integer, JsonType.nullValue},
      volatile: true,
    ),
    // Null when no pass has run yet.
    FieldSpec(
      'lastPassAt',
      types: {JsonType.integer, JsonType.nullValue},
      volatile: true,
    ),
    // Whether lastPassAt is a trusted answer.
    FieldSpec('witnessed', types: {JsonType.boolean}),
    // Null when no trusted time has been seen yet.
    FieldSpec(
      'believed',
      types: {JsonType.integer, JsonType.nullValue},
      volatile: true,
    ),
  ],
);

/// The `.cellar-state` owner at 1.0.
const cellarStateFormat1_0 = StoreSpec(
  owner: 'cellar_state',
  major: 1,
  minor: 0,
  names: [
    NameRule(
      'state',
      pattern: r'^\.cellar-state$',
      nameClass: NameClass.owned,
      record: _stateRecord,
    ),
  ],
);
