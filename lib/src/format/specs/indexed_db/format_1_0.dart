/// The IndexedDB backend at 1.0.0, transcribed from the code of
/// tag v1.0.0. A 1.0.0 database is
/// `{name}__{partition}` at version 1, with one object store, `files`, whose
/// rows are the chunked layer's manifests and chunks. Its literal names and
/// values are frozen: this file imports the vocabulary only.
library;

import 'package:cellar/src/format/spec_types.dart';

/// One row of `files`, without its body. The body is a binary value
/// (a `Uint8Array`), which no JSON type describes; the test checks its length
/// against the fixture's, not this record.
const indexedDbFilesRow1_0 = RecordSpec(
  'files row',
  fields: [
    FieldSpec('contentType', types: {JsonType.string, JsonType.nullValue}),
    FieldSpec('metadata', types: {JsonType.object}),
    FieldSpec('writtenAt', types: {JsonType.integer}, volatile: true),
  ],
);

/// The IndexedDB backend at 1.0.0. The store has no key path: the key is passed
/// on every write, and names are the strings `files/<key>`. A row at a bare key
/// that no manifest names is an object: 1.0.0's backing store wrote such rows.
/// One whose key ends in `__g<number>__c<number>` cannot be told from a chunk
/// that an interrupted write left. It is read, replaced and deleted by its key,
/// and a prefix delete takes it, but it is in no listing, no count and no size
/// total, and the drain leaves it. It goes too when the key before its
/// `__g<number>__c<number>` is written or deleted, since 1.0.0 treated every
/// such row as the chunk space of that key.
const indexedDbFormat1_0 = StoreSpec(
  owner: 'indexed_db',
  major: 1,
  minor: 0,
  databaseVersion: 1,
  names: [
    NameRule(
      'manifest',
      pattern: r'^files/.+__manifest$',
      nameClass: NameClass.owned,
      record: indexedDbFilesRow1_0,
    ),
    NameRule(
      'chunk',
      pattern: r'^files/.+__g[0-9]+__c[0-9]+$',
      nameClass: NameClass.owned,
      record: indexedDbFilesRow1_0,
    ),
  ],
);
