/// The chunked layer at 1.0.0, transcribed from the 1.0.0 tree
/// (`scratch/t-1185/inventory-1.md`, chunked). The layer keeps each object as a
/// manifest and its chunks, as records of the backing store. Format 1 has no
/// mark: a key with a manifest is chunked, and there is no version. Its literal
/// names and values are frozen: this file imports the vocabulary only.
library;

import 'package:cellar/src/format/spec_types.dart';

/// The metadata a manifest holds, under the three layer names. The caller's own
/// names share the same map and are not part of this record. 1.0.0 wrote no
/// checksum name, so none is listed.
const chunkedManifestMetadata1_0 = RecordSpec(
  'chunked manifest metadata',
  fields: [
    FieldSpec('generation', types: {JsonType.string}, pattern: r'^[0-9]+$'),
    FieldSpec('chunkCount', types: {JsonType.string}, pattern: r'^[0-9]+$'),
    FieldSpec('totalSize', types: {JsonType.string}, pattern: r'^[0-9]+$'),
  ],
);

/// The chunked layer at 1.0.0. The chunk size is per instance (64 KiB by
/// default), so it is a rule, not a stored number.
const chunkedFormat1_0 = StoreSpec(
  owner: 'chunked',
  major: 1,
  minor: 0,
  constants: {'defaultChunkSize': 65536},
  names: [
    NameRule(
      'manifest',
      pattern: r'^.+__manifest$',
      nameClass: NameClass.owned,
      record: chunkedManifestMetadata1_0,
    ),
    // One chunk of a generation: its body, and no metadata of its own.
    NameRule(
      'chunk',
      pattern: r'^.+__g[0-9]+__c[0-9]+$',
      nameClass: NameClass.owned,
    ),
  ],
);
