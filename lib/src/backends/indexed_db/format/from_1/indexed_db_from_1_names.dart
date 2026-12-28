// This file names one released format. Its fixtures prove it; a change must
// keep every fixture of its format passing.
/// Frozen names of the 1.0.0 IndexedDB layout.
library;

/// The store holding one 1.0.0 record per object, or per manifest.
const String indexedDbFrom1FilesStore = 'files';

/// The suffix of a 1.0.0 manifest record's key.
const String indexedDbFrom1ManifestSuffix = '__manifest';

/// The metadata key naming a manifest record's generation.
const String indexedDbFrom1GenerationField = 'generation';

/// The metadata key naming a manifest record's chunk count.
const String indexedDbFrom1ChunkCountField = 'chunkCount';

/// The metadata key naming a manifest record's total body size.
const String indexedDbFrom1TotalSizeField = 'totalSize';

/// The shape of a 1.0.0 chunk record's key.
const String indexedDbFrom1ChunkKeyPattern = r'^(.+)__g([0-9]+)__c([0-9]+)$';

/// The prefix of the lock guarding a 1.0.0 record's generation.
const String indexedDbFrom1LeasePrefix = 'v1:';
